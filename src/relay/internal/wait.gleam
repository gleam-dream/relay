//// Waits for another process's answer. A caller of a stdio or in-process
//// client waits only here, so each wait ends with the answer, the other process, its deadline
//// or its cancellation, whichever comes first.

import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import http_gun/cancellation.{type Token}

/// When to stop waiting: at a monotonic millisecond, or once a token is
/// cancelled.
pub type Limit {
  Limit(until: Option(Int), cancellation: Option(Token))
}

/// Why a wait ended without an answer.
pub type Ended {
  /// The process was gone before it was asked, so nothing reached it.
  NotRunning
  /// The process exited without answering.
  Stopped
  Cancelled
  Expired
}

pub const unlimited = Limit(None, None)

/// The longest timer Erlang accepts, about 49 days.
pub const longest_ms = 4_294_967_295

// HTTP Gun's token can be asked whether it was cancelled but sends nothing
// to select on, so a wait with a token wakes up this often.
const poll_ms = 10

@external(erlang, "relay_ffi", "monotonic_time_ms")
fn now() -> Int

/// Runs `sending`, then waits until `owner` answers on `reply`. An answer
/// `owner` sent before it exited still counts.
pub fn for(
  reply: Subject(a),
  from owner: Pid,
  limit limit: Limit,
  sending sending: fn() -> Nil,
) -> Result(a, Ended) {
  let monitor = process.monitor(owner)
  sending()
  let outcome =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(down) { Error(gone(down)) })
    |> receive(limit)
  process.demonitor_process(monitor)
  result.flatten(outcome)
}

fn gone(down: process.Down) -> Ended {
  case down.reason == process.Abnormal(atom.to_dynamic(atom.create("noproc"))) {
    True -> NotRunning
    False -> Stopped
  }
}

/// The next message of `selector`, or `Cancelled` or `Expired`.
pub fn receive(
  selector: process.Selector(a),
  limit: Limit,
) -> Result(a, Ended) {
  let left =
    option.map(limit.until, fn(at) { int.clamp(at - now(), 0, longest_ms) })
  let slice = case limit.cancellation {
    Some(_) -> int.min(poll_ms, option.unwrap(left, poll_ms))
    None -> option.unwrap(left, longest_ms)
  }
  case is_cancelled(limit) {
    True -> Error(Cancelled)
    False ->
      case process.selector_receive(selector, slice), ended(limit) {
        Ok(message), _ -> Ok(message)
        Error(Nil), Some(reason) -> Error(reason)
        Error(Nil), None -> receive(selector, limit)
      }
  }
}

/// Why a wait within this limit would end now.
pub fn ended(limit: Limit) -> Option(Ended) {
  case is_cancelled(limit), limit.until {
    True, _ -> Some(Cancelled)
    False, Some(at) ->
      case now() >= at {
        True -> Some(Expired)
        False -> None
      }
    False, None -> None
  }
}

fn is_cancelled(limit: Limit) -> Bool {
  case limit.cancellation {
    Some(token) -> cancellation.is_cancelled(token)
    None -> False
  }
}
