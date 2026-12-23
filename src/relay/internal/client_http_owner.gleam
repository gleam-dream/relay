//// Owns one HTTP client's header acquisition and opening budget. The caller
//// retains its HTTP Gun body; this process supplies only cancellation.

import gleam/erlang/process.{type Pid, type Subject}
import gleam/option.{type Option, None, Some}
import gleam/result
import http_gun/cancellation.{type Token}
import relay/internal/wait

pub type Failure {
  TimedOut
  /// The caller cancelled the request or closed the client.
  Cancelled
  /// The client went away, and nobody closed it.
  Orphaned
  HeadersFailed
}

pub opaque type Owner {
  Owner(commands: Subject(Message), pid: Pid, token: Token)
}

type Message {
  Headers(Result(List(#(String, String)), String))
  Finish(Subject(Option(Failure)))
  Established(Subject(Result(Nil, Failure)))
  Down(process.Down)
  LinkedExit(process.ExitMessage)
}

type Phase {
  Acquiring(Subject(Result(#(List(#(String, String)), Owner), Failure)))
  Opening
  Streaming
  Stopped(Failure)
}

type State {
  State(
    owner: Owner,
    caller: process.Monitor,
    peer: Option(#(Pid, process.Monitor)),
    worker: Option(#(Pid, process.Monitor)),
    phase: Phase,
    opening_deadline: Int,
    stream_deadline: Option(Int),
    cancellation: Option(Token),
  )
}

@external(erlang, "relay_ffi", "rescue_run")
fn rescue(run: fn() -> a) -> Result(a, String)

// The owned HTTP peer has one explicit close signal. Borrowed clients do not.
pub fn peer_lifetime() -> Pid {
  let parent = process.self()
  process.spawn_unlinked(fn() {
    let monitor = process.monitor(parent)
    let _ =
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(_) { Nil })
      |> process.selector_receive_forever
    Nil
  })
}

/// Closes the client. Every request owner that is asked later knows it.
pub fn end_peer(peer: Pid) -> Nil {
  process.kill(peer)
  // Returns once the peer has taken the signal.
  let _ = process.is_alive(peer)
  Nil
}

pub fn acquire(
  headers: fn() -> List(#(String, String)),
  opening_deadline: Int,
  stream_deadline: Option(Int),
  cancellation: Option(Token),
  peer: Option(Pid),
) -> Result(#(List(#(String, String)), Owner), Failure) {
  let caller = process.self()
  let reply = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      process.trap_exits(True)
      let parent = process.monitor(caller)
      use token <- cancellation.with_token
      let commands = process.new_subject()
      let owner = Owner(commands, process.self(), token)
      let worker =
        process.spawn(fn() { process.send(commands, Headers(rescue(headers))) })
      loop(State(
        owner,
        parent,
        option.map(peer, fn(pid) { #(pid, process.monitor(pid)) }),
        Some(#(worker, process.monitor(worker))),
        Acquiring(reply),
        opening_deadline,
        stream_deadline,
        cancellation,
      ))
    })
  wait.for(reply, from: pid, limit: wait.unlimited, sending: fn() { Nil })
  |> result.unwrap(Error(HeadersFailed))
}

pub fn token(owner: Owner) -> Token {
  owner.token
}

pub fn finish(owner: Owner) -> Option(Failure) {
  let reason =
    ask(owner, Finish)
    |> result.unwrap(Some(Orphaned))
  // Nothing of the request outlives this call.
  let _ =
    wait.for(process.new_subject(), owner.pid, wait.unlimited, fn() { Nil })
  reason
}

pub fn establish(owner: Owner) -> Result(Nil, Failure) {
  ask(owner, Established) |> result.unwrap(Error(Cancelled))
}

fn ask(
  owner: Owner,
  message: fn(Subject(a)) -> Message,
) -> Result(a, wait.Ended) {
  let reply = process.new_subject()
  use <- wait.for(reply, from: owner.pid, limit: wait.unlimited)
  process.send(owner.commands, message(reply))
}

fn limit(state: State) -> wait.Limit {
  case state.phase {
    Streaming -> wait.Limit(state.stream_deadline, state.cancellation)
    Stopped(_) -> wait.unlimited
    Acquiring(_) | Opening ->
      wait.Limit(Some(state.opening_deadline), state.cancellation)
  }
}

fn failure(state: State) -> Option(Failure) {
  case state.phase, wait.ended(limit(state)) {
    Stopped(reason), _ -> Some(reason)
    _, Some(wait.Expired) -> Some(TimedOut)
    _, Some(_) -> Some(Cancelled)
    _, None -> None
  }
}

fn is_peer(state: State, monitor: process.Monitor) -> Bool {
  option.map(state.peer, fn(peer) { peer.1 == monitor })
  |> option.unwrap(False)
}

// Only `end_peer` kills the peer; otherwise it ends with the process that
// connected the client.
fn peer_end(reason: process.ExitReason) -> Failure {
  case reason {
    process.Killed -> Cancelled
    process.Normal | process.Abnormal(_) -> Orphaned
  }
}

// The HTTP client may tell the caller of a close before the peer's exit gets
// here. That exit is on its way once the peer is dead, so it is waited for.
fn final_failure(state: State) -> Option(Failure) {
  case failure(state), state.peer {
    None, Some(#(pid, monitor)) ->
      case process.is_alive(pid) {
        True -> None
        False ->
          process.new_selector()
          |> process.select_specific_monitor(monitor, fn(down) {
            Some(peer_end(down.reason))
          })
          |> process.selector_receive_forever
      }
    reason, _ -> reason
  }
}

fn stop_worker(worker: Option(#(Pid, process.Monitor))) -> Nil {
  case worker {
    None -> Nil
    Some(#(pid, monitor)) -> {
      process.kill(pid)
      let _ =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive_forever
      Nil
    }
  }
}

fn loop(state: State) -> Nil {
  case state.phase, failure(state) {
    Acquiring(reply), Some(reason) -> {
      stop_worker(state.worker)
      process.send(reply, Error(reason))
    }
    Opening, Some(reason) | Streaming, Some(reason) -> {
      cancellation.cancel(state.owner.token)
      loop(State(..state, phase: Stopped(reason)))
    }
    _, _ -> receive(state)
  }
}

fn receive(state: State) -> Nil {
  let selector =
    process.new_selector()
    |> process.select(state.owner.commands)
    |> process.select_monitors(Down)
    |> process.select_trapped_exits(LinkedExit)
  case wait.receive(selector, limit(state)) {
    // `failure` tells why.
    Error(_) -> loop(state)
    Ok(Down(process.ProcessDown(monitor: monitor, reason: reason, ..))) ->
      case monitor == state.caller, is_peer(state, monitor), state.phase {
        True, _, _ -> stop_worker(state.worker)
        False, True, Acquiring(reply) -> {
          stop_worker(state.worker)
          process.send(reply, Error(peer_end(reason)))
        }
        False, True, Stopped(_) -> loop(state)
        False, True, _ -> {
          cancellation.cancel(state.owner.token)
          loop(State(..state, phase: Stopped(peer_end(reason))))
        }
        False, False, Acquiring(reply) ->
          process.send(reply, Error(HeadersFailed))
        False, False, _ -> loop(state)
      }
    Ok(Down(process.PortDown(..))) -> loop(state)
    Ok(LinkedExit(_)) -> loop(state)
    Ok(Headers(result)) -> {
      stop_worker(state.worker)
      let state = State(..state, worker: None)
      case state.phase, failure(state), result {
        Acquiring(reply), Some(reason), _ -> process.send(reply, Error(reason))
        Acquiring(reply), None, Error(_) ->
          process.send(reply, Error(HeadersFailed))
        Acquiring(reply), None, Ok(headers) -> {
          process.send(reply, Ok(#(headers, state.owner)))
          loop(State(..state, phase: Opening))
        }
        _, _, _ -> loop(state)
      }
    }
    Ok(Finish(reply)) -> process.send(reply, final_failure(state))
    Ok(Established(reply)) ->
      case failure(state) {
        Some(reason) -> {
          process.send(reply, Error(reason))
          loop(state)
        }
        None -> {
          process.send(reply, Ok(Nil))
          loop(State(..state, phase: Streaming))
        }
      }
  }
}
