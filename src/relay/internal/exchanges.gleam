//// One process owns every call and listen stream of a connection that Relay
//// keeps open: a stdio child or an in-process runtime.
////
//// The owner keeps a table of exchanges, and each event is one step on it.
//// What the peer sends goes to the exchange it names, or is dropped when the
//// table has none. An answer, a deadline, a cancellation, the exit of the
//// caller and the loss of the peer each end one entry, and the entry knows
//// whether its request was sent.
////
//// The owner never waits for the peer, so it keeps every deadline itself. A
//// caller has no timer: it stops on the owner's answer or exit. Each question
//// gets exactly one answer, so an answer never reaches a wait that was given
//// up, and nothing is left in the caller's mailbox.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import http_gun/cancellation.{type Token}
import relay/internal/wait

/// How many unread notifications one stream keeps.
pub const max_unread = 256

/// Why an exchange ended without the answer its caller waited for.
pub type Failure {
  /// There was no peer to send the request to.
  NotRunning
  /// The peer does not take a request of this size or depth.
  Refused
  /// Too many calls already wait for their turn.
  Busy(limit: Int)
  TimedOut
  /// The time ran out before the request had its turn; it was never sent.
  TimedOutUnsent
  Cancelled
  /// The exchange ended before the request had its turn; it was never sent.
  CancelledUnsent
  /// The peer ended while the call was in flight.
  Exited
  /// The client was closed while the call was in flight.
  ClientClosed
  /// The stream was acknowledged and is over.
  StreamEnded
  Malformed(detail: String)
}

/// How to reach the peer. The owner calls these functions, so none may wait for
/// the peer.
pub type Link(key, input) {
  Link(
    write: fn(key, BitArray) -> Result(Nil, Failure),
    /// Tells the peer that a request it was sent has ended.
    cancel: fn(key) -> Nil,
    close: fn() -> Nil,
    reader: Reader(key, input),
  )
}

/// Turns what the peer sent into events. It returns its successor, which
/// remembers an incomplete frame.
pub type Reader(key, input) {
  Reader(read: fn(input) -> #(List(Event(key)), Reader(key, input)))
}

pub type Event(key) {
  /// The last frame of an exchange.
  Answer(exchange: key, frame: BitArray)
  /// A frame that leaves its exchange open.
  Notification(exchange: key, frame: BitArray)
  /// The peer ended the exchange.
  Finished(exchange: key)
  /// The peer broke the protocol; nothing it sends can be trusted any more.
  Broken(detail: String)
  /// The peer is gone.
  Gone
}

pub opaque type Owner(key, input) {
  Owner(commands: Subject(Command(key, input)), input: Subject(input), pid: Pid)
}

type Reply =
  Subject(Result(BitArray, Failure))

type Kind {
  Call
  Listen
}

type Command(key, input) {
  Attach(
    open: fn() -> Result(Link(key, input), Nil),
    reply: Subject(Result(Nil, Nil)),
  )
  Begin(key: key, kind: Kind, frame: BitArray, deadline: Int, reply: Reply)
  Next(key: key, deadline: Int, reply: Reply)
  /// The caller is done with the exchange, whatever its state.
  GiveUp(key: key)
  /// The time of the question with this reply subject ran out.
  Expired(key: key, reply: Reply)
  CallerDown(process.Down)
  Input(input)
  Close(reply: Subject(Nil))
}

/// Somebody who waits for an answer until a deadline.
type Asker {
  Asker(reply: Reply, deadline: Int, timer: process.Timer)
}

/// A request that has not been sent.
type Waiting(key) {
  Waiting(key: key, kind: Kind, frame: BitArray, asker: Asker, caller: Monitor)
}

/// An exchange the peer knows.
type Exchange {
  Exchange(caller: Monitor, phase: Phase)
}

type Phase {
  Sent(kind: Kind, asker: Asker)
  /// An acknowledged stream. Either nothing is unread or nobody reads.
  Open(unread: List(BitArray), readers: List(Asker))
  /// The peer or Relay ended the stream; its reader still gets what is
  /// unread, and then this failure.
  Over(unread: List(BitArray), failure: Failure)
}

type State(key, input) {
  State(
    link: Option(Link(key, input)),
    /// Why the link broke, until a caller was told.
    unreported: Option(String),
    /// Oldest first.
    waiting: List(Waiting(key)),
    exchanges: Dict(key, Exchange),
    /// `Some(n)` sends one call at a time while at most `n` calls wait.
    max_waiting: Option(Int),
    self: Subject(Command(key, input)),
  )
}

@external(erlang, "relay_ffi", "monotonic_time_ms")
fn monotonic_ms() -> Int

// --- callers -----------------------------------------------------------------

/// Starts an owner without a peer. With `max_waiting` one call is in flight at
/// a time and at most that many wait behind it.
pub fn start(
  max_waiting max_waiting: Option(Int),
) -> Result(Owner(key, input), Nil) {
  actor.new_with_initialiser(5000, fn(commands) {
    let input = process.new_subject()
    let selector =
      process.new_selector()
      |> process.select(commands)
      |> process.select_map(input, Input)
      |> process.select_monitors(CallerDown)
    State(
      link: None,
      unreported: None,
      waiting: [],
      exchanges: dict.new(),
      max_waiting: max_waiting,
      self: commands,
    )
    |> actor.initialised
    |> actor.selecting(selector)
    |> actor.returning(#(commands, input))
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
  |> result.map(fn(started) {
    Owner(started.data.0, started.data.1, started.pid)
  })
  |> result.replace_error(Nil)
}

/// Where the peer's output goes.
pub fn input(owner: Owner(key, input)) -> Subject(input) {
  owner.input
}

/// Runs `open` in the owner and uses its link from then on.
pub fn attach(
  owner: Owner(key, input),
  timeout_ms: Int,
  open: fn() -> Result(Link(key, input), Nil),
) -> Result(Nil, Nil) {
  let reply = process.new_subject()
  let limit = wait.Limit(Some(monotonic_ms() + timeout_ms), None)
  wait.for(reply, from: owner.pid, limit: limit, sending: fn() {
    process.send(owner.commands, Attach(open, reply))
  })
  |> result.replace_error(Nil)
  |> result.flatten
}

/// Sends one call and waits for its answer.
pub fn call(
  owner: Owner(key, input),
  key: key,
  frame: BitArray,
  until deadline: Int,
  cancellation cancellation: Option(Token),
) -> Result(BitArray, Failure) {
  ask(owner, key, cancellation, Begin(key, Call, frame, deadline, _))
}

/// Opens a stream and waits for the first frame about it: its acknowledgement,
/// or an answer that refuses it.
pub fn listen(
  owner: Owner(key, input),
  key: key,
  frame: BitArray,
  until deadline: Int,
  cancellation cancellation: Option(Token),
) -> Result(BitArray, Failure) {
  ask(owner, key, cancellation, Begin(key, Listen, frame, deadline, _))
}

/// The next notification of a stream, or `None` when none arrived by the
/// deadline. `cancellation` ends the wait and the stream.
pub fn next(
  owner: Owner(key, input),
  key: key,
  until deadline: Int,
  cancellation cancellation: Option(Token),
) -> Result(Option(BitArray), Failure) {
  case ask(owner, key, cancellation, Next(key, deadline, _)) {
    Ok(frame) -> Ok(Some(frame))
    Error(TimedOut) -> Ok(None)
    Error(NotRunning) | Error(Exited) -> Error(StreamEnded)
    Error(failure) -> Error(failure)
  }
}

/// Ends one exchange; the others go on.
pub fn give_up(owner: Owner(key, input), key: key) -> Nil {
  process.send(owner.commands, GiveUp(key))
}

/// Ends every exchange, closes the peer and stops the owner.
pub fn close(owner: Owner(key, input)) -> Nil {
  let reply = process.new_subject()
  let _ =
    wait.for(reply, from: owner.pid, limit: wait.unlimited, sending: fn() {
      process.send(owner.commands, Close(reply))
    })
  Nil
}

// Asks one question and waits for its one answer. A cancelled caller gives the
// exchange up and still takes the answer: it says whether the request was sent,
// or it is the result that was already there.
fn ask(
  owner: Owner(key, input),
  key: key,
  cancellation: Option(Token),
  question: fn(Reply) -> Command(key, input),
) -> Result(BitArray, Failure) {
  let reply = process.new_subject()
  let wait = fn(cancellation, command) {
    wait.for(
      reply,
      from: owner.pid,
      limit: wait.Limit(None, cancellation),
      sending: fn() { process.send(owner.commands, command) },
    )
  }
  let outcome = case wait(cancellation, question(reply)) {
    Error(wait.Cancelled) -> wait(None, GiveUp(key))
    outcome -> outcome
  }
  case outcome {
    Ok(answer) -> answer
    Error(wait.NotRunning) -> Error(NotRunning)
    Error(_) -> Error(Exited)
  }
}

// --- the table ---------------------------------------------------------------

fn handle(
  state: State(key, input),
  command: Command(key, input),
) -> actor.Next(State(key, input), Command(key, input)) {
  case command {
    Attach(open, reply) -> {
      let link = open()
      process.send(reply, result.replace(link, Nil))
      actor.continue(State(..state, link: option.from_result(link)))
    }
    Begin(key, kind, frame, deadline, reply) ->
      actor.continue(begin(state, key, kind, frame, deadline, reply))
    Next(key, deadline, reply) ->
      actor.continue(read(state, key, deadline, reply))
    GiveUp(key) -> actor.continue(end(state, key, Cancelled))
    Expired(key, reply) -> actor.continue(expire(state, key, reply))
    CallerDown(down) ->
      actor.continue(case held_by(state, down) {
        Ok(key) -> end(state, key, Cancelled)
        Error(Nil) -> state
      })
    Input(input) ->
      actor.continue(case state.link {
        // Sent before the link was closed.
        None -> state
        Some(link) -> {
          let #(events, reader) = link.reader.read(input)
          State(..state, link: Some(Link(..link, reader: reader)))
          |> list.fold(events, _, receive)
        }
      })
    Close(reply) -> {
      let _ = lose_link(state, ClientClosed)
      process.send(reply, Nil)
      actor.stop()
    }
  }
}

fn begin(
  state: State(key, input),
  key: key,
  kind: Kind,
  frame: BitArray,
  deadline: Int,
  reply: Reply,
) -> State(key, input) {
  let full = case kind, state.max_waiting {
    Call, Some(limit) ->
      case
        call_in_flight(state)
        && list.count(state.waiting, fn(waiting) { waiting.kind == Call })
        >= limit
      {
        True -> Some(limit)
        False -> None
      }
    _, _ -> None
  }
  case full, process.subject_owner(reply) {
    Some(limit), _ -> {
      process.send(reply, Error(Busy(limit)))
      state
    }
    None, Error(Nil) -> state
    None, Ok(caller) -> {
      let asker = asker(state, key, deadline, reply)
      let request = Waiting(key, kind, frame, asker, process.monitor(caller))
      State(..state, waiting: list.append(state.waiting, [request])) |> advance
    }
  }
}

// Sends the requests whose turn has come.
fn advance(state: State(key, input)) -> State(key, input) {
  let held = option.is_some(state.max_waiting) && call_in_flight(state)
  case state.waiting {
    [request, ..rest] if !held ->
      State(..state, waiting: rest) |> send(request) |> advance
    _ -> state
  }
}

fn call_in_flight(state: State(key, input)) -> Bool {
  dict.values(state.exchanges)
  |> list.any(fn(exchange) {
    case exchange.phase {
      Sent(Call, _) -> True
      _ -> False
    }
  })
}

fn send(state: State(key, input), request: Waiting(key)) -> State(key, input) {
  let refuse = fn(failure) {
    process.demonitor_process(request.caller)
    answer(request.asker, Error(failure))
    state
  }
  case state.link {
    None ->
      case state.unreported {
        None -> refuse(NotRunning)
        Some(detail) -> State(..refuse(Malformed(detail)), unreported: None)
      }
    Some(link) -> {
      use <- bool.lazy_guard(!waits(request.asker), fn() {
        refuse(CancelledUnsent)
      })
      use <- bool.lazy_guard(monotonic_ms() >= request.asker.deadline, fn() {
        refuse(TimedOutUnsent)
      })
      case link.write(request.key, request.frame) {
        Error(failure) -> refuse(failure)
        Ok(Nil) ->
          Exchange(request.caller, Sent(request.kind, request.asker))
          |> put(state, request.key, _)
      }
    }
  }
}

fn read(
  state: State(key, input),
  key: key,
  deadline: Int,
  reply: Reply,
) -> State(key, input) {
  let answer = fn(outcome, state) {
    process.send(reply, outcome)
    state
  }
  case dict.get(state.exchanges, key) {
    Ok(Exchange(phase: Open([frame, ..unread], readers), ..) as exchange) ->
      put(state, key, Exchange(..exchange, phase: Open(unread, readers)))
      |> answer(Ok(frame), _)
    Ok(Exchange(phase: Open([], readers), ..) as exchange) ->
      case monotonic_ms() >= deadline {
        True -> answer(Error(TimedOut), state)
        False -> {
          let readers =
            list.append(readers, [asker(state, key, deadline, reply)])
          put(state, key, Exchange(..exchange, phase: Open([], readers)))
        }
      }
    Ok(Exchange(phase: Over([frame, ..unread], failure), ..) as exchange) ->
      put(state, key, Exchange(..exchange, phase: Over(unread, failure)))
      |> answer(Ok(frame), _)
    Ok(Exchange(phase: Over([], failure), ..) as exchange) ->
      answer(Error(failure), remove(state, key, exchange))
    Ok(Exchange(phase: Sent(..), ..)) | Error(Nil) ->
      answer(Error(StreamEnded), state)
  }
}

fn receive(state: State(key, input), event: Event(key)) -> State(key, input) {
  case event {
    Broken(detail) -> lose_link(state, Malformed(detail))
    Gone -> lose_link(state, Exited)
    Answer(key, frame) -> {
      use exchange, phase <- known(state, key)
      case phase {
        Sent(_, asker) -> {
          answer(asker, Ok(frame))
          remove(state, key, exchange) |> advance
        }
        Open(unread, readers) ->
          deliver(state, key, exchange, unread, readers, frame)
          |> finish(key, StreamEnded)
        Over(..) -> state
      }
    }
    Notification(key, frame) -> {
      use exchange, phase <- known(state, key)
      case phase {
        Sent(Listen, asker) -> {
          answer(asker, Ok(frame))
          put(state, key, Exchange(..exchange, phase: Open([], [])))
        }
        Open(unread, readers) ->
          deliver(state, key, exchange, unread, readers, frame)
        // Progress of a call, which the client does not report.
        Sent(Call, _) | Over(..) -> state
      }
    }
    Finished(key) -> {
      use exchange, phase <- known(state, key)
      case phase {
        Sent(_, asker) -> {
          answer(asker, Error(Exited))
          remove(state, key, exchange) |> advance
        }
        Open(..) -> finish(state, key, StreamEnded)
        Over(..) -> state
      }
    }
  }
}

fn known(
  state: State(key, input),
  key: key,
  then: fn(Exchange, Phase) -> State(key, input),
) -> State(key, input) {
  case dict.get(state.exchanges, key) {
    Ok(exchange) -> then(exchange, exchange.phase)
    // A late frame, or one that names nothing Relay asked for.
    Error(Nil) -> state
  }
}

// Hands a frame to the first reader who still waits, or keeps it. A stream
// whose reader is too slow ends; the peer is told.
fn deliver(
  state: State(key, input),
  key: key,
  exchange: Exchange,
  unread: List(BitArray),
  readers: List(Asker),
  frame: BitArray,
) -> State(key, input) {
  case readers {
    [reader, ..readers] ->
      case waits(reader) {
        True -> {
          answer(reader, Ok(frame))
          put(state, key, Exchange(..exchange, phase: Open(unread, readers)))
        }
        False -> deliver(state, key, exchange, unread, readers, frame)
      }
    [] ->
      case list.length(unread) >= max_unread {
        False -> {
          let unread = list.append(unread, [frame])
          put(state, key, Exchange(..exchange, phase: Open(unread, [])))
        }
        True -> {
          tell(state, key)
          let failure =
            Malformed(
              "the listen stream had more than "
              <> int.to_string(max_unread)
              <> " unread notifications",
            )
          put(state, key, Exchange(..exchange, phase: Over(unread, failure)))
        }
      }
  }
}

// Ends an open stream that the peer already ended. What is unread stays for
// its reader.
fn finish(
  state: State(key, input),
  key: key,
  failure: Failure,
) -> State(key, input) {
  use exchange, phase <- known(state, key)
  case phase {
    Open([], readers) -> {
      list.each(readers, answer(_, Error(failure)))
      remove(state, key, exchange)
    }
    Open(unread, _) ->
      put(state, key, Exchange(..exchange, phase: Over(unread, failure)))
    Sent(..) | Over(..) -> state
  }
}

// Ends an exchange that the peer has not ended.
fn end(
  state: State(key, input),
  key: key,
  failure: Failure,
) -> State(key, input) {
  let #(found, waiting) =
    list.partition(state.waiting, fn(request) { request.key == key })
  let state = State(..state, waiting: waiting)
  list.each(found, fn(request) {
    process.demonitor_process(request.caller)
    answer(request.asker, Error(unsent(failure)))
  })
  use exchange, phase <- known(state, key)
  case phase {
    Sent(_, asker) -> {
      tell(state, key)
      answer(asker, Error(failure))
    }
    Open(_, readers) -> {
      tell(state, key)
      list.each(readers, answer(_, Error(failure)))
    }
    Over(..) -> Nil
  }
  remove(state, key, exchange) |> advance
}

fn unsent(failure: Failure) -> Failure {
  case failure {
    TimedOut -> TimedOutUnsent
    _ -> CancelledUnsent
  }
}

fn expire(
  state: State(key, input),
  key: key,
  reply: Reply,
) -> State(key, input) {
  case dict.get(state.exchanges, key) {
    Ok(Exchange(phase: Open(unread, readers), ..) as exchange) -> {
      // Only the wait ended. No reader is found when it was just answered.
      let #(expired, readers) =
        list.partition(readers, fn(reader) { reader.reply == reply })
      list.each(expired, answer(_, Error(TimedOut)))
      put(state, key, Exchange(..exchange, phase: Open(unread, readers)))
    }
    Ok(Exchange(phase: Over(..), ..)) -> state
    Ok(Exchange(phase: Sent(..), ..)) | Error(Nil) -> end(state, key, TimedOut)
  }
}

// Closes the link and ends what depended on it.
fn lose_link(state: State(key, input), failure: Failure) -> State(key, input) {
  option.map(state.link, fn(link) { link.close() })
  let never_sent = case failure {
    ClientClosed -> CancelledUnsent
    _ -> NotRunning
  }
  list.each(state.waiting, fn(request) {
    process.demonitor_process(request.caller)
    answer(request.asker, Error(never_sent))
  })
  let told =
    dict.values(state.exchanges)
    |> list.any(fn(exchange) {
      case exchange.phase {
        Sent(..) -> True
        Open(..) | Over(..) -> False
      }
    })
  State(..state, link: None, waiting: [], unreported: case failure {
    Malformed(detail) if !told -> Some(detail)
    _ -> None
  })
  |> dict.fold(state.exchanges, _, fn(state, key, exchange) {
    case exchange.phase {
      Sent(_, asker) -> {
        answer(asker, Error(failure))
        remove(state, key, exchange)
      }
      Open(..) -> finish(state, key, StreamEnded)
      Over(..) -> state
    }
  })
}

// The exchange whose caller this monitor watched.
fn held_by(state: State(key, input), down: process.Down) -> Result(key, Nil) {
  let sent = fn() {
    dict.to_list(state.exchanges)
    |> list.find(fn(entry) { { entry.1 }.caller == down.monitor })
    |> result.map(fn(entry) { entry.0 })
  }
  list.find(state.waiting, fn(request) { request.caller == down.monitor })
  |> result.map(fn(request) { request.key })
  |> result.lazy_or(sent)
}

fn put(
  state: State(key, input),
  key: key,
  exchange: Exchange,
) -> State(key, input) {
  State(..state, exchanges: dict.insert(state.exchanges, key, exchange))
}

fn remove(
  state: State(key, input),
  key: key,
  exchange: Exchange,
) -> State(key, input) {
  process.demonitor_process(exchange.caller)
  State(..state, exchanges: dict.delete(state.exchanges, key))
}

fn tell(state: State(key, input), key: key) -> Nil {
  case state.link {
    Some(link) -> link.cancel(key)
    None -> Nil
  }
}

fn asker(
  state: State(key, input),
  key: key,
  deadline: Int,
  reply: Reply,
) -> Asker {
  let left = int.clamp(deadline - monotonic_ms(), 0, wait.longest_ms)
  Asker(
    reply,
    deadline,
    process.send_after(state.self, left, Expired(key, reply)),
  )
}

fn answer(asker: Asker, outcome: Result(BitArray, Failure)) -> Nil {
  process.cancel_timer(asker.timer)
  process.send(asker.reply, outcome)
}

fn waits(asker: Asker) -> Bool {
  process.subject_owner(asker.reply)
  |> result.map(process.is_alive)
  |> result.unwrap(False)
}
