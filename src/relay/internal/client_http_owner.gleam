//// Owns one HTTP client's header acquisition and opening budget. The caller
//// retains its HTTP Gun body; this process supplies only cancellation.

import gleam/bool
import gleam/erlang/process.{type Pid, type Subject}
import gleam/option.{type Option, None, Some}
import gleam/result
import http_gun
import http_gun/cancellation.{type Token}
import http_gun/config as gun_config
import relay/internal/wait

pub type Failure {
  /// The time to open the request ran out.
  OpeningExpired
  Cancelled
  /// The client was closed, or the process that connected it exited.
  PeerClosed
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
    peer: Option(Pid),
    worker: Option(#(Pid, process.Monitor)),
    phase: Phase,
    opening_deadline: Int,
    cancellation: Option(Token),
  )
}

@external(erlang, "relay_ffi", "rescue_run")
fn rescue(run: fn() -> a) -> Result(a, String)

/// Starts the HTTP Gun client that Relay owns, and the process that stands for
/// it. That process ends at `close_peer`, or when the HTTP Gun client or the
/// connecting process ends, and it always stops the HTTP Gun client first. A
/// crash of the HTTP Gun client still reaches the connecting process.
pub fn start_peer(
  settings: gun_config.Config,
) -> Result(#(http_gun.Client, Pid), http_gun.StartError) {
  let reply = process.new_subject()
  let pid =
    process.spawn(fn() {
      process.trap_exits(True)
      let started = http_gun.start(settings)
      process.send(reply, started)
      use gun <- result.map(started)
      let exit =
        process.new_selector()
        |> process.select_trapped_exits(fn(exit) { exit })
        |> process.selector_receive_forever
      http_gun.stop(gun)
      use <- bool.guard(exit.reason == process.Normal, Nil)
      process.kill(process.self())
    })
  wait.for(reply, from: pid, limit: wait.unlimited, sending: fn() { Nil })
  |> result.unwrap(Error(http_gun.StartFailed))
  |> result.map(fn(gun) { #(gun, pid) })
}

/// Closes the client, and returns when nothing of it is left.
pub fn close_peer(pid: Pid) -> Nil {
  ended(pid, fn() { process.send_exit(pid) })
}

fn ended(pid: Pid, after: fn() -> Nil) -> Nil {
  let _ = wait.for(process.new_subject(), pid, wait.unlimited, after)
  Nil
}

pub fn acquire(
  headers: fn() -> List(#(String, String)),
  opening_deadline: Int,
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
      // Wakes the owner; `failure` looks at the peer itself.
      let _ = option.map(peer, process.monitor)
      let state =
        State(
          owner,
          parent,
          peer,
          None,
          Acquiring(reply),
          opening_deadline,
          cancellation,
        )
      // No headers are computed for a call that has already ended.
      use <- bool.lazy_guard(failure(state) != None, fn() { loop(state) })
      let worker =
        process.spawn(fn() { process.send(commands, Headers(rescue(headers))) })
      loop(State(..state, worker: Some(#(worker, process.monitor(worker)))))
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
    |> result.unwrap(Some(Cancelled))
  // Nothing of the request outlives this call.
  ended(owner.pid, fn() { Nil })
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
    // HTTP Gun keeps the deadline and the token of an established stream.
    Streaming | Stopped(_) -> wait.unlimited
    Acquiring(_) | Opening ->
      wait.Limit(Some(state.opening_deadline), state.cancellation)
  }
}

fn failure(state: State) -> Option(Failure) {
  let peer_closed =
    option.map(state.peer, fn(pid) { !process.is_alive(pid) })
    |> option.unwrap(False)
  case state.phase, wait.ended(limit(state)) {
    Stopped(reason), _ -> Some(reason)
    _, _ if peer_closed -> Some(PeerClosed)
    _, Some(wait.Expired) -> Some(OpeningExpired)
    _, Some(_) -> Some(Cancelled)
    _, None -> None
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
    Ok(Down(process.ProcessDown(monitor: monitor, ..))) ->
      case state.phase, state.worker {
        _, worker if monitor == state.caller -> stop_worker(worker)
        Acquiring(reply), Some(#(_, worker)) if monitor == worker ->
          process.send(reply, Error(HeadersFailed))
        // The peer is gone, which `failure` tells.
        _, _ -> loop(state)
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
    Ok(Finish(reply)) -> process.send(reply, failure(state))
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
