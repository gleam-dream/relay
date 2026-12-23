//// The client side of the stdio transport: one child process, one request
//// at a time, newline framing, and listen streams read from the same pipe.
////
//// A request belongs to its caller. The actor writes it only while the
//// caller still waits: a request whose deadline passed, whose caller
//// cancelled or whose caller exited before its turn is answered without
//// being written. While a request is in flight the actor monitors its
//// caller and cancels the request when the caller exits. A wait for a
//// notification serves requests that arrive meanwhile.
////
//// The child may answer or notify an exchange before it reads that it ended.
//// Such a frame is dropped as it arrives: a notification unless its stream is
//// open, a response when its id was given up.
////
//// The command is held in a closure, so `string.inspect` and crash reports
//// print a function reference instead of the executable and its arguments.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import http_gun/cancellation.{type Token}
import relay/internal/stdio_frames.{
  type Framer, Frame, FrameOversized, InvalidTrailingBytes, feed_framer,
  new_framer,
}
import relay/internal/wait

const max_buffered_frames = 256

// How many ids are remembered of given-up calls that were not answered yet,
// and as many of closed streams. Ids are unique, so forgetting the oldest only
// matters for a response more than this many cancellations late.
const max_abandoned = 256

/// Why a request failed.
pub type Failure {
  /// No child is running: it never started or it exited earlier.
  NotRunning
  /// The listen stream was acknowledged and is over: it was closed, or its
  /// child or client is gone.
  StreamEnded
  /// Too many calls are already waiting for the child.
  Busy(limit: Int)
  TimedOut
  /// The request's time ran out while it waited for its turn; it was never
  /// written to the child.
  TimedOutUnsent
  /// The child exited while the request was in flight.
  Exited
  /// The client was closed while the request was in flight.
  ClientClosed
  /// The caller cancelled the request; the child was told.
  Cancelled
  /// The caller cancelled the request while it waited for its turn; it was
  /// never written to the child.
  CancelledUnsent
  TooLarge(limit: Int)
  Malformed(detail: String)
}

pub opaque type Client {
  Client(subject: Subject(Message), owner: Pid)
}

type Message {
  OpenPort(command: fn() -> Command, reply: Subject(Result(Nil, Nil)))
  Request(
    bytes: BitArray,
    id: String,
    /// Monotonic milliseconds after which the caller no longer waits.
    deadline: Int,
    max_pending: Int,
    reply: Subject(Result(BitArray, Failure)),
  )
  /// The caller of `id`, a call or a listen stream, gave up, whether the
  /// exchange is in progress, still waiting or already answered.
  GiveUp(id: String)
  /// The caller of the exchange in progress exited.
  CallerDown
  Subscribe(
    bytes: BitArray,
    id: String,
    deadline: Int,
    reply: Subject(Result(BitArray, Failure)),
  )
  NextNotification(
    id: String,
    deadline: Int,
    reply: Subject(Result(Option(BitArray), Failure)),
  )
  ClientPortMessage(PortMessage)
  CloseClient(reply: Subject(Nil))
}

type PortMessage {
  PortData(BitArray)
  PortExit(Int)
}

type State {
  State(
    port: Option(Pid),
    framer: Framer,
    frames: List(BitArray),
    notifications: List(BitArray),
    /// The listen streams that were written and not closed, by id, each with
    /// the monitor of its caller.
    open: Dict(String, process.Monitor),
    /// Ids of calls whose caller gave up and that were not answered yet,
    /// newest first, at most `max_abandoned`.
    abandoned: List(String),
    /// Ids of closed streams, newest first, at most `max_abandoned`. Apart from
    /// calls, so that many short streams cannot displace a slow call.
    closed: List(String),
    subject: Subject(Message),
    /// Messages for the owner. The exit of an open stream's caller arrives
    /// here as that caller's `GiveUp`.
    mailbox: process.Selector(Message),
    max_frame_bytes: Int,
  )
}

/// What to launch: the executable, its arguments, and the variables added
/// to the child's allow-listed environment.
pub type Command {
  Command(
    executable: String,
    arguments: List(String),
    environment: List(#(String, String)),
  )
}

@external(erlang, "relay_ffi", "start_stdio_client_port")
fn start_port(
  executable: String,
  args: List(String),
  environment: List(#(String, String)),
  subject: Subject(Message),
) -> Result(Pid, String)

@external(erlang, "relay_ffi", "send_stdio_client_command")
fn send_command(port: Pid, bytes: BitArray) -> Nil

@external(erlang, "relay_ffi", "close_stdio_client_port")
fn close_port_owner(port: Pid) -> Nil

@external(erlang, "relay_ffi", "monotonic_time_ms")
fn monotonic_ms() -> Int

@external(erlang, "relay_ffi", "mailbox_size")
fn mailbox_size(pid: Pid) -> Int

/// Starts the child. `command` returns what to launch; the executable is
/// launched directly, never through a shell, with an allow-listed
/// environment and the command's own variables.
pub fn connect(
  command: fn() -> Command,
  timeout_ms: Int,
  max_frame_bytes: Int,
) -> Result(Client, Nil) {
  let started =
    actor.new_with_initialiser(5000, fn(subject) {
      let mailbox = process.new_selector() |> process.select(subject)
      State(
        port: None,
        framer: new_framer(max_frame_bytes),
        frames: [],
        notifications: [],
        open: dict.new(),
        abandoned: [],
        closed: [],
        subject: subject,
        mailbox: mailbox,
        max_frame_bytes: max_frame_bytes,
      )
      |> actor.initialised
      |> actor.selecting(mailbox)
      |> actor.returning(subject)
      |> Ok
    })
    |> actor.on_message(handle_message)
    |> actor.start
  case started {
    Error(_) -> Error(Nil)
    Ok(started) -> {
      let client = Client(started.data, started.pid)
      let reply = process.new_subject()
      let limit = answered_by(monotonic_ms() + timeout_ms, None)
      let opened = fn() {
        process.send(client.subject, OpenPort(command, reply))
      }
      case wait.for(reply, from: client.owner, limit: limit, sending: opened) {
        Ok(Ok(Nil)) -> Ok(client)
        _ -> {
          close(client)
          Error(Nil)
        }
      }
    }
  }
}

/// Writes one frame and waits for its response. When `cancellation` ends the
/// wait, the child receives `notifications/cancelled`.
pub fn request(
  client: Client,
  bytes: BitArray,
  id: String,
  until deadline: Int,
  cancellation cancellation: Option(Token),
  max_bytes max_bytes: Int,
  max_pending max_pending: Int,
) -> Result(BitArray, Failure) {
  let limit = answered_by(deadline, cancellation)
  let busy = mailbox_size(client.owner) >= max_pending
  case busy {
    True -> Error(Busy(max_pending))
    False ->
      ask(client, id, limit, Request(bytes, id, deadline, max_pending, _))
      |> result.try(within(_, max_bytes))
  }
}

// The owner ends every wait at the deadline itself, because only it knows
// whether the frame was written. This long after it, the owner is busy with
// another exchange and the caller stops waiting.
const settle_ms = 1000

fn answered_by(deadline: Int, cancellation: Option(Token)) -> wait.Limit {
  wait.Limit(Some(deadline + settle_ms), cancellation)
}

// Sends one command of exchange `id` and waits for its answer. A cancelled
// caller gives the exchange up, and the owner's last word still counts: an
// answer that was already there, or that nothing was written.
fn ask(
  client: Client,
  id: String,
  limit: wait.Limit,
  message: fn(Subject(Result(a, Failure))) -> Message,
) -> Result(a, Failure) {
  let reply = process.new_subject()
  let send = fn(message) { fn() { process.send(client.subject, message) } }
  case wait.for(reply, client.owner, limit, send(message(reply))) {
    Ok(answer) -> answer
    Error(wait.NotRunning) -> Error(NotRunning)
    Error(wait.Stopped) -> Error(Exited)
    Error(wait.Expired) -> Error(TimedOut)
    Error(wait.Cancelled) -> {
      let limit = answered_by(monotonic_ms(), None)
      case wait.for(reply, client.owner, limit, send(GiveUp(id))) {
        Ok(Ok(answer)) -> Ok(answer)
        Ok(Error(CancelledUnsent)) -> Error(CancelledUnsent)
        _ -> Error(Cancelled)
      }
    }
  }
}

fn within(frame: BitArray, max_bytes: Int) -> Result(BitArray, Failure) {
  case bit_array.byte_size(frame) > max_bytes {
    True -> Error(TooLarge(max_bytes))
    False -> Ok(frame)
  }
}

/// Opens a `subscriptions/listen` exchange and returns its acknowledgement.
/// `cancellation` ends the wait and the stream.
pub fn subscribe(
  client: Client,
  bytes: BitArray,
  id: String,
  until deadline: Int,
  cancellation cancellation: Option(Token),
  max_bytes max_bytes: Int,
) -> Result(BitArray, Failure) {
  let limit = answered_by(deadline, cancellation)
  ask(client, id, limit, Subscribe(bytes, id, deadline, _))
  |> result.try(within(_, max_bytes))
}

/// The next notification of one listen exchange, or `None` when none
/// arrived by the deadline. `cancellation` ends the wait and the stream.
pub fn next_notification(
  client: Client,
  id: String,
  until deadline: Int,
  cancellation cancellation: Option(Token),
  max_bytes max_bytes: Int,
) -> Result(Option(BitArray), Failure) {
  let limit = answered_by(deadline, cancellation)
  case ask(client, id, limit, NextNotification(id, deadline, _)) {
    Ok(Some(frame)) -> within(frame, max_bytes) |> result.map(Some)
    Error(TimedOut) -> Ok(None)
    Error(NotRunning) | Error(Exited) -> Error(StreamEnded)
    other -> other
  }
}

/// Ends one listen exchange; the child stays running.
pub fn cancel_subscription(client: Client, id: String) -> Nil {
  process.send(client.subject, GiveUp(id))
}

/// Closes the child and stops the client.
pub fn close(client: Client) -> Nil {
  let reply = process.new_subject()
  let _ =
    wait.for(
      reply,
      from: client.owner,
      limit: answered_by(monotonic_ms(), None),
      sending: fn() { process.send(client.subject, CloseClient(reply)) },
    )
  Nil
}

// --- actor -------------------------------------------------------------------

type Await {
  Answered(frame: BitArray, state: State, queued: List(Message))
  Failed(failure: Failure, state: State, queued: List(Message))
  CloseRequested(failure: Failure, state: State, queued: List(Message))
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    OpenPort(command, reply) -> {
      let Command(executable, args, environment) = command()
      case start_port(executable, args, environment, state.subject) {
        Error(_) -> {
          process.send(reply, Error(Nil))
          proceed(state)
        }
        Ok(port) -> {
          process.send(reply, Ok(Nil))
          proceed(State(..state, port: Some(port)))
        }
      }
    }
    Request(bytes, id, deadline, _, reply) ->
      case admit(state, id, deadline, reply) {
        Error(failure) -> {
          process.send(reply, Error(failure))
          proceed(state)
        }
        Ok(#(port, caller)) ->
          settle(
            state,
            id,
            exchange(state, port, caller, bytes, id, deadline, []),
            reply_to(reply),
          )
      }
    Subscribe(bytes, id, deadline, reply) ->
      case admit(state, id, deadline, reply) {
        Error(failure) -> {
          process.send(reply, Error(failure))
          proceed(state)
        }
        Ok(#(port, caller)) -> {
          // Recorded before the child can notify it.
          let state = open_stream(state, id, caller)
          send_command(port, bit_array.append(bytes, <<"\n">>))
          settle(
            state,
            id,
            await_notification(state, deadline, id, [], state.mailbox),
            reply_to(reply),
          )
        }
      }
    NextNotification(id, deadline, reply) ->
      case dict.has_key(state.open, id) {
        False -> {
          process.send(reply, Error(StreamEnded))
          proceed(state)
        }
        True -> {
          // A listener that exits stops its wait, like a wait that ran out.
          let #(selector, monitor) = case process.subject_owner(reply) {
            Ok(listener) -> {
              let monitor = process.monitor(listener)
              #(watching(state, monitor), Some(monitor))
            }
            Error(Nil) -> #(state.mailbox, None)
          }
          let outcome = await_notification(state, deadline, id, [], selector)
          option.map(monitor, process.demonitor_process)
          case outcome {
            Answered(frame, next, queued) -> {
              process.send(reply, Ok(Some(frame)))
              requeue(next, queued)
            }
            Failed(TimedOut, next, queued) -> {
              process.send(reply, Ok(None))
              requeue(next, queued)
            }
            other ->
              settle(
                state,
                id,
                other,
                #(
                  fn(frame) { process.send(reply, Ok(Some(frame))) },
                  fn(failure) { process.send(reply, Error(failure)) },
                ),
              )
          }
        }
      }
    GiveUp(id) -> proceed(give_up(state, id))
    // The monitor of a finished exchange; nothing is in progress.
    CallerDown -> proceed(state)
    ClientPortMessage(PortData(chunk)) ->
      case collect(state, chunk) {
        Ok(state) -> proceed(state)
        // The child still runs and so do its streams.
        Error(_) -> proceed(clear(state))
      }
    ClientPortMessage(PortExit(_)) -> proceed(reset(State(..state, port: None)))
    CloseClient(reply) -> {
      close_port(state.port)
      process.send(reply, Nil)
      actor.stop()
    }
  }
}

fn reply_to(
  reply: Subject(Result(BitArray, Failure)),
) -> #(fn(BitArray) -> Nil, fn(Failure) -> Nil) {
  #(fn(frame) { process.send(reply, Ok(frame)) }, fn(failure) {
    process.send(reply, Error(failure))
  })
}

fn settle(
  state: State,
  id: String,
  outcome: Await,
  reply: #(fn(BitArray) -> Nil, fn(Failure) -> Nil),
) -> actor.Next(State, Message) {
  let #(answer, fail) = reply
  case outcome {
    Answered(frame, next, queued) -> {
      answer(frame)
      requeue(next, queued)
    }
    Failed(Cancelled, next, queued) -> {
      fail(Cancelled)
      requeue(next, queued)
    }
    // The child was asked and has not answered: only this exchange ends.
    Failed(TimedOut, next, queued) -> {
      fail(TimedOut)
      case dict.has_key(next.open, id) {
        True -> give_up(next, id)
        False -> withdraw(next, id)
      }
      |> requeue(queued)
    }
    Failed(failure, failed, queued) -> {
      close_port(failed.port)
      fail(failure)
      requeue(reset(State(..state, port: None)), queued)
    }
    CloseRequested(failure, _, queued) -> {
      close_port(state.port)
      fail(failure)
      reject_queued(queued)
      actor.stop()
    }
  }
}

fn requeue(state: State, queued: List(Message)) -> actor.Next(State, Message) {
  list.each(list.reverse(queued), fn(message) {
    process.send(state.subject, message)
  })
  proceed(state)
}

fn reject_queued(queued: List(Message)) -> Nil {
  list.each(queued, fn(message) {
    case message {
      OpenPort(_, reply) -> process.send(reply, Error(Nil))
      Request(reply: reply, ..) -> process.send(reply, Error(ClientClosed))
      Subscribe(reply: reply, ..) -> process.send(reply, Error(ClientClosed))
      NextNotification(reply: reply, ..) ->
        process.send(reply, Error(ClientClosed))
      CloseClient(reply) -> process.send(reply, Nil)
      GiveUp(_) | CallerDown | ClientPortMessage(_) -> Nil
    }
  })
}

// Decides whether a call or listen is still worth writing when its turn
// comes. `Ok` carries the child and the caller to monitor.
fn admit(
  state: State,
  id: String,
  deadline: Int,
  reply: Subject(Result(BitArray, Failure)),
) -> Result(#(Pid, Pid), Failure) {
  let caller = case process.subject_owner(reply) {
    Ok(caller) ->
      case process.is_alive(caller) {
        True -> Ok(caller)
        False -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
  case state.port, list.contains(state.abandoned, id), caller {
    None, _, _ -> Error(NotRunning)
    _, True, _ | _, _, Error(Nil) -> Error(CancelledUnsent)
    Some(port), False, Ok(caller) ->
      case monotonic_ms() >= deadline {
        True -> Error(TimedOutUnsent)
        False -> Ok(#(port, caller))
      }
  }
}

// Writes one admitted request and waits for its response while monitoring
// its caller.
fn exchange(
  state: State,
  port: Pid,
  caller: Pid,
  bytes: BitArray,
  id: String,
  deadline: Int,
  queued: List(Message),
) -> Await {
  send_command(port, bit_array.append(bytes, <<"\n">>))
  let monitor = process.monitor(caller)
  let outcome =
    await_response(state, deadline, id, queued, watching(state, monitor))
  process.demonitor_process(monitor)
  outcome
}

fn watching(
  state: State,
  monitor: process.Monitor,
) -> process.Selector(Message) {
  state.mailbox
  |> process.select_specific_monitor(monitor, fn(_) { CallerDown })
}

// Removes the queued call or listen with this id, returning its reply
// subject.
fn take_request(
  queued: List(Message),
  id: String,
) -> Result(#(Subject(Result(BitArray, Failure)), List(Message)), Nil) {
  case
    list.split_while(queued, fn(message) {
      case message {
        Request(id: found, ..) | Subscribe(id: found, ..) -> found != id
        _ -> True
      }
    })
  {
    #(before, [Request(reply: reply, ..), ..after])
    | #(before, [Subscribe(reply: reply, ..), ..after]) ->
      Ok(#(reply, list.append(before, after)))
    _ -> Error(Nil)
  }
}

fn proceed(state: State) -> actor.Next(State, Message) {
  actor.continue(state) |> actor.with_selector(state.mailbox)
}

fn open_stream(state: State, id: String, caller: Pid) -> State {
  let monitor = process.monitor(caller)
  State(
    ..state,
    open: dict.insert(state.open, id, monitor),
    mailbox: process.select_specific_monitor(state.mailbox, monitor, fn(_) {
      GiveUp(id)
    }),
  )
}

// Forgets an open stream; the child is not told.
fn drop_stream(state: State, id: String) -> State {
  case dict.get(state.open, id) {
    Error(Nil) -> state
    Ok(monitor) -> {
      process.demonitor_process(monitor)
      State(
        ..state,
        open: dict.delete(state.open, id),
        mailbox: process.deselect_specific_monitor(state.mailbox, monitor),
      )
    }
  }
}

// Ends an exchange that is not in progress. An open stream is known to the
// child; anything else is still waiting in the mailbox or was answered.
fn give_up(state: State, id: String) -> State {
  case dict.has_key(state.open, id), list.contains(state.closed, id) {
    True, _ -> {
      tell_cancelled(state, id)
      let state = drop_stream(state, id)
      State(..state, closed: remember(state.closed, id)) |> discard_unread
    }
    False, True -> state
    False, False -> abandon(state, id)
  }
}

// Tells the child that the call it was sent has ended.
fn withdraw(state: State, id: String) -> State {
  tell_cancelled(state, id)
  abandon(state, id)
}

fn tell_cancelled(state: State, id: String) -> Nil {
  case state.port {
    Some(port) -> send_command(port, cancellation_frame(id))
    None -> Nil
  }
}

fn abandon(state: State, id: String) -> State {
  State(..state, abandoned: remember(state.abandoned, id)) |> discard_unread
}

fn remember(ids: List(String), id: String) -> List(String) {
  let others = list.filter(ids, fn(found) { found != id })
  list.take([id, ..others], max_abandoned)
}

// Drops the buffered frames that nobody may still read.
fn discard_unread(state: State) -> State {
  let #(state, frames) = still_read(state, state.frames)
  let #(state, notifications) = still_read(state, state.notifications)
  State(..state, frames: frames, notifications: notifications)
}

// The frames that somebody may still read. A given-up call that was answered
// is forgotten, so it takes no place among the remembered ids.
fn still_read(
  state: State,
  frames: List(BitArray),
) -> #(State, List(BitArray)) {
  let #(kept, dropped) = list.partition(frames, expected(state, _))
  let answered = list.map(dropped, response_id)
  let abandoned =
    list.filter(state.abandoned, fn(id) {
      !list.contains(answered, Ok(Some(id)))
    })
  #(State(..state, abandoned: abandoned), kept)
}

// Whether somebody may still read this frame.
fn expected(state: State, frame: BitArray) -> Bool {
  case subscription_id(frame), response_id(frame) {
    Ok(id), _ -> dict.has_key(state.open, id)
    _, Ok(Some(id)) ->
      !list.contains(state.abandoned, id) && !list.contains(state.closed, id)
    _, _ -> True
  }
}

// Serves, in arrival order, the requests that queued up during a wait for a
// notification, then resumes that wait.
fn serve_queued(
  state: State,
  queued: List(Message),
  resume: fn(State, List(Message)) -> Await,
) -> Await {
  // `queued` is newest first; take the oldest request out of it.
  let #(earlier, from_request) =
    list.reverse(queued)
    |> list.split_while(fn(message) {
      case message {
        Request(..) -> False
        _ -> True
      }
    })
  case from_request {
    [Request(bytes, id, deadline, _, reply), ..later] ->
      serve(
        state,
        bytes,
        id,
        deadline,
        reply,
        list.reverse(list.append(earlier, later)),
        resume,
      )
    _ -> resume(state, queued)
  }
}

// Serves one request inside a wait for a notification. A failure that
// costs the child also ends the wait.
fn serve(
  state: State,
  bytes: BitArray,
  id: String,
  deadline: Int,
  reply: Subject(Result(BitArray, Failure)),
  queued: List(Message),
  resume: fn(State, List(Message)) -> Await,
) -> Await {
  case admit(state, id, deadline, reply) {
    Error(failure) -> {
      process.send(reply, Error(failure))
      serve_queued(state, queued, resume)
    }
    Ok(#(port, caller)) ->
      case exchange(state, port, caller, bytes, id, deadline, queued) {
        Answered(frame, next, queued) -> {
          process.send(reply, Ok(frame))
          serve_queued(next, queued, resume)
        }
        Failed(Cancelled, next, queued) -> {
          process.send(reply, Error(Cancelled))
          serve_queued(next, queued, resume)
        }
        // The request's own deadline passed, not the notification wait's:
        // give the request up as a cancelled one and resume the wait.
        Failed(TimedOut, next, queued) -> {
          process.send(reply, Error(TimedOut))
          serve_queued(withdraw(next, id), queued, resume)
        }
        Failed(failure, ..) as failed -> {
          process.send(reply, Error(failure))
          failed
        }
        CloseRequested(failure, ..) as closing -> {
          process.send(reply, Error(failure))
          closing
        }
      }
  }
}

fn await_response(
  state: State,
  deadline: Int,
  id: String,
  queued: List(Message),
  selector: process.Selector(Message),
) -> Await {
  case state.frames {
    [frame, ..rest] ->
      case response_id(frame) {
        Error(detail) -> Failed(Malformed(detail), state, queued)
        Ok(Some(found)) if found == id ->
          Answered(frame, State(..state, frames: rest), queued)
        Ok(Some(_)) ->
          Failed(
            Malformed("the response id did not match the request"),
            state,
            queued,
          )
        Ok(None) ->
          case enqueue_notification(State(..state, frames: rest), frame) {
            Error(detail) -> Failed(Malformed(detail), state, queued)
            Ok(next) -> await_response(next, deadline, id, queued, selector)
          }
      }
    [] ->
      receive(
        state,
        deadline,
        queued,
        fn(next, queued) {
          await_response(next, deadline, id, queued, selector)
        },
        Some(id),
        selector,
      )
  }
}

fn await_notification(
  state: State,
  deadline: Int,
  id: String,
  queued: List(Message),
  selector: process.Selector(Message),
) -> Await {
  let open = dict.has_key(state.open, id)
  case take_notification(state.notifications, id) {
    // The stream was closed during the wait; the child stays usable.
    _ if !open -> Failed(Cancelled, state, queued)
    Ok(#(frame, rest)) ->
      Answered(frame, State(..state, notifications: rest), queued)
    Error(Nil) ->
      case state.frames {
        [frame, ..rest] ->
          case belongs_to(frame, id) {
            True -> Answered(frame, State(..state, frames: rest), queued)
            False ->
              case enqueue_notification(State(..state, frames: rest), frame) {
                Error(detail) -> Failed(Malformed(detail), state, queued)
                Ok(next) ->
                  await_notification(next, deadline, id, queued, selector)
              }
          }
        [] ->
          receive(
            state,
            deadline,
            queued,
            fn(next, queued) {
              await_notification(next, deadline, id, queued, selector)
            },
            None,
            selector,
          )
      }
  }
}

// Waits for the next message while a request or stream waits. `in_flight`
// is the request awaiting its response, or `None` during a wait for a
// notification. Requests that arrive during a response wait are queued and
// replayed afterwards; a wait for a notification serves them at once.
fn receive(
  state: State,
  deadline: Int,
  queued: List(Message),
  continue: fn(State, List(Message)) -> Await,
  in_flight: Option(String),
  selector: process.Selector(Message),
) -> Await {
  let remaining = deadline - monotonic_ms()
  case remaining <= 0 {
    True -> Failed(TimedOut, state, queued)
    False ->
      case process.selector_receive(selector, remaining) {
        Error(Nil) -> Failed(TimedOut, state, queued)
        Ok(ClientPortMessage(PortData(chunk))) ->
          case collect(state, chunk) {
            Error(detail) -> Failed(Malformed(detail), state, queued)
            Ok(next) -> continue(next, queued)
          }
        Ok(ClientPortMessage(PortExit(_))) ->
          Failed(Exited, State(..state, port: None), queued)
        Ok(CloseClient(reply)) -> {
          process.send(reply, Nil)
          CloseRequested(ClientClosed, state, queued)
        }
        // Handled at once, also while another exchange is in progress: until
        // the child knows, it keeps notifying a stream nobody reads.
        Ok(GiveUp(target)) ->
          case in_flight == Some(target), take_request(queued, target) {
            True, _ -> Failed(Cancelled, withdraw(state, target), queued)
            // It leaves the queue unwritten.
            False, Ok(#(reply, queued)) -> {
              process.send(reply, Error(CancelledUnsent))
              receive(state, deadline, queued, continue, in_flight, selector)
            }
            False, Error(Nil) -> continue(give_up(state, target), queued)
          }
        Ok(CallerDown) ->
          case in_flight {
            Some(id) -> Failed(Cancelled, withdraw(state, id), queued)
            None -> Failed(TimedOut, state, queued)
          }
        Ok(Request(bytes, id, request_deadline, _, reply))
          if in_flight == None
        -> serve(state, bytes, id, request_deadline, reply, queued, continue)
        // A call that arrives while another is in flight waits in `queued`,
        // out of the mailbox the caller's check reads: bound it here.
        Ok(Request(max_pending: max_pending, reply: reply, ..) as request) ->
          case waiting_requests(queued) >= max_pending {
            True -> {
              process.send(reply, Error(Busy(max_pending)))
              receive(state, deadline, queued, continue, in_flight, selector)
            }
            False ->
              receive(
                state,
                deadline,
                [request, ..queued],
                continue,
                in_flight,
                selector,
              )
          }
        Ok(other) ->
          receive(
            state,
            deadline,
            [other, ..queued],
            continue,
            in_flight,
            selector,
          )
      }
  }
}

fn waiting_requests(queued: List(Message)) -> Int {
  list.count(queued, fn(message) {
    case message {
      Request(..) -> True
      _ -> False
    }
  })
}

fn collect(state: State, chunk: BitArray) -> Result(State, String) {
  let #(framer, results) = feed_framer(state.framer, chunk)
  use frames <- result.try(
    list.try_map(results, fn(found) {
      case found {
        Frame(frame) -> Ok(frame)
        FrameOversized(..) -> Error("a response frame exceeds the byte limit")
        InvalidTrailingBytes(_) ->
          Error("a response ended with unterminated data")
      }
    }),
  )
  let #(state, frames) = still_read(state, frames)
  let combined = list.append(state.frames, frames)
  case list.length(combined) > max_buffered_frames {
    True -> Error("the frame buffer exceeded its bound")
    False -> Ok(State(..state, framer: framer, frames: combined))
  }
}

fn enqueue_notification(
  state: State,
  frame: BitArray,
) -> Result(State, String) {
  case list.length(state.notifications) >= max_buffered_frames {
    True -> Error("the notification buffer exceeded its bound")
    False ->
      Ok(
        State(..state, notifications: list.append(state.notifications, [frame])),
      )
  }
}

fn take_notification(
  notifications: List(BitArray),
  id: String,
) -> Result(#(BitArray, List(BitArray)), Nil) {
  case list.split_while(notifications, fn(frame) { !belongs_to(frame, id) }) {
    #(_, []) -> Error(Nil)
    #(before, [found, ..after]) -> Ok(#(found, list.append(before, after)))
  }
}

// The child is gone and its streams with it.
fn reset(state: State) -> State {
  dict.keys(state.open) |> list.fold(clear(state), drop_stream)
}

fn clear(state: State) -> State {
  State(
    ..state,
    framer: new_framer(state.max_frame_bytes),
    frames: [],
    notifications: [],
    abandoned: [],
    closed: [],
  )
}

fn close_port(port: Option(Pid)) -> Nil {
  case port {
    Some(port) -> close_port_owner(port)
    None -> Nil
  }
}

fn cancellation_frame(id: String) -> BitArray {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("method", json.string("notifications/cancelled")),
    #(
      "params",
      json.object([
        #("requestId", json.string(id)),
        #("reason", json.string("cancelled by the client")),
      ]),
    ),
  ])
  |> json.to_string
  |> bit_array.from_string
  |> bit_array.append(<<"\n">>)
}

fn parse(frame: BitArray) -> Result(Dynamic, String) {
  use text <- result.try(
    bit_array.to_string(frame) |> result.replace_error("a frame was not UTF-8"),
  )
  json.parse(text, decode.dynamic)
  |> result.replace_error("a frame was not valid JSON")
}

// `Some(id)` for a response, `None` for a notification.
fn response_id(frame: BitArray) -> Result(Option(String), String) {
  use value <- result.try(parse(frame))
  case decode.run(value, decode.at(["jsonrpc"], decode.string)) {
    Ok("2.0") ->
      case decode.run(value, decode.at(["id"], decode.dynamic)) {
        Ok(raw) ->
          case decode.run(raw, decode.string) {
            Ok(id) -> Ok(Some(id))
            Error(_) -> Error("a response id was not a string")
          }
        Error(_) ->
          case decode.run(value, decode.at(["method"], decode.string)) {
            Ok(_) -> Ok(None)
            Error(_) -> Error("the peer sent a frame without an id or method")
          }
      }
    _ -> Error("the peer sent malformed JSON-RPC")
  }
}

fn belongs_to(frame: BitArray, id: String) -> Bool {
  subscription_id(frame) == Ok(id)
}

fn subscription_id(frame: BitArray) -> Result(String, Nil) {
  use value <- result.try(parse(frame) |> result.replace_error(Nil))
  decode.run(
    value,
    decode.at(
      ["params", "_meta", "io.modelcontextprotocol/subscriptionId"],
      decode.string,
    ),
  )
  |> result.replace_error(Nil)
}
