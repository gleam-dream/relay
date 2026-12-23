//// The client side of the stdio transport: launches the child process and
//// frames its output as newline-delimited JSON-RPC. `relay/internal/exchanges`
//// owns the calls and streams.
////
//// The command is held in a closure, so `string.inspect` and crash reports
//// print a function reference instead of the executable and its arguments.

import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/result
import relay/internal/exchanges.{type Event, type Link, type Reader}
import relay/internal/stdio_frames.{
  type Framer, Frame, FrameOversized, InvalidTrailingBytes, feed_framer,
  new_framer,
}

pub type Client =
  exchanges.Owner(String, FromChild)

/// What the processes at the port tell the owner. `relay_ffi` builds these.
pub type FromChild {
  Output(BitArray)
  /// The pipe has taken the last request.
  Taken
}

/// What to launch: the executable, its arguments, and the variables added
/// to the child's allow-listed environment. `exit_grace_ms` is how long it may
/// run once its input has ended.
pub type Command {
  Command(
    executable: String,
    arguments: List(String),
    environment: List(#(String, String)),
    exit_grace_ms: Int,
  )
}

// Runs a command and ends its whole process group with it, or once Relay is
// gone. Its arguments are the seconds before TERM, the seconds from TERM to
// KILL, the paths of `cat` and `sleep`, and the command with its arguments.
// These are never read as shell text.
//
// Erlang starts each program as the leader of its own process group. The
// launcher, the command and all that the command starts share that group, and
// signals go to group 0, the sender's own. So no process id is needed, and no
// signal can reach another program. KILL always comes last, whoever has left by
// then.
//
// Three things end the group. The first part of the pipeline copies the input
// and sees it end. The loop sees that `erl_child_setup`, the parent, went with
// the VM, or that Relay ended this shell because unread bytes hide the end of
// the input. The last part sees the command exit; it ends the shell, whose exit
// Relay sees.
const launcher =
  "
grace=$1 force=$2 cat=$3 sleep=$4
shift 4
finish() {
  trap '' TERM
  \"$sleep\" \"$grace\"
  kill -TERM 0
  \"$sleep\" \"$force\"
  kill -KILL 0
}
exec 3<&0 </dev/null
(
  while kill -0 \"$PPID\" && kill -0 \"$$\"; do \"$sleep\" 1; done
  finish
) 3<&- >/dev/null 2>&1 &
{
  \"$cat\" <&3
  exec 3<&- >&- 2>&-
  finish
} | {
  exec 3<&-
  \"$@\"
  trap '' TERM
  (
    \"$sleep\" \"$force\"
    kill -KILL 0
  ) </dev/null >/dev/null 2>&1 &
  kill -TERM 0
}
"

const force_after_seconds = 2

@external(erlang, "relay_ffi", "start_stdio_client_port")
fn start_port(
  executable: String,
  args: List(String),
  environment: List(#(String, String)),
  launcher: #(String, Int, Int),
  output: Subject(FromChild),
) -> Result(Pid, String)

@external(erlang, "relay_ffi", "send_stdio_client_request")
fn send_request(port: Pid, bytes: BitArray) -> Nil

@external(erlang, "relay_ffi", "send_stdio_client_notification")
fn send_notification(port: Pid, bytes: BitArray) -> Nil

@external(erlang, "relay_ffi", "close_stdio_client_port")
fn close_port_owner(port: Pid) -> Nil

/// Starts the child. The process that owns its port sends the child's output to
/// the owner and exits with the child, after the last output. `command` returns
/// what to launch, with an allow-listed environment and the command's own
/// variables. A fixed launcher runs it and ends it with the client. One call
/// is in flight at a time, and at most `max_pending` requests wait behind it.
/// `rejected` learns why output that is not MCP closed the child. It runs in
/// the owner, so it must not wait.
pub fn connect(
  command: fn() -> Command,
  timeout_ms timeout_ms: Int,
  max_frame_bytes max_frame_bytes: Int,
  max_pending max_pending: Int,
  rejected rejected: fn(String) -> Nil,
) -> Result(Client, Nil) {
  exchanges.start(
    max_waiting: Some(max_pending),
    timeout_ms: timeout_ms,
    open: fn(output) {
      let Command(executable:, arguments:, environment:, exit_grace_ms:) =
        command()
      // A shell's `sleep` need not know fractions, so the grace rounds up.
      let grace = { int.max(0, exit_grace_ms) + 999 } / 1000
      let launcher = #(launcher, grace, force_after_seconds)
      start_port(executable, arguments, environment, launcher, output)
      |> result.map(link(_, max_frame_bytes, rejected))
      |> result.replace_error(Nil)
    },
  )
}

fn link(
  port: Pid,
  max_frame_bytes: Int,
  rejected: fn(String) -> Nil,
) -> Link(String, FromChild) {
  exchanges.Link(
    peer: port,
    write: fn(_, frame) {
      send_request(port, bit_array.append(frame, <<"\n">>))
    },
    cancel: fn(id) { send_notification(port, cancellation_frame(id)) },
    close: fn() { close_port_owner(port) },
    violated: rejected,
    reader: reader(new_framer(max_frame_bytes)),
  )
}

fn reader(framer: Framer) -> Reader(String, FromChild) {
  exchanges.Reader(fn(sent) {
    use chunk <- output(sent, framer)
    let #(framer, found) = feed_framer(framer, chunk)
    let events =
      list.filter_map(found, fn(found) {
        case found {
          Frame(frame) -> event(frame)
          FrameOversized(..) ->
            Ok(exchanges.Broken("a response frame exceeds the byte limit"))
          InvalidTrailingBytes(_) ->
            Ok(exchanges.Broken("a response ended with unterminated data"))
        }
      })
    #(events, reader(framer))
  })
}

fn output(
  sent: FromChild,
  framer: Framer,
  then: fn(BitArray) -> #(List(Event(String)), Reader(String, FromChild)),
) -> #(List(Event(String)), Reader(String, FromChild)) {
  case sent {
    Output(chunk) -> then(chunk)
    Taken -> #([exchanges.Taken], reader(framer))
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

// The exchange a frame belongs to. A notification that names no stream is
// dropped, because nobody can read it.
fn event(frame: BitArray) -> Result(Event(String), Nil) {
  case parse(frame) {
    Error(detail) -> Ok(exchanges.Broken(detail))
    Ok(message) -> {
      let text = fn(path) {
        decode.run(message, decode.at(path, decode.string))
        |> result.replace_error(Nil)
      }
      let has_id =
        decode.run(message, decode.at(["id"], decode.dynamic)) |> result.is_ok
      case text(["jsonrpc"]), has_id, text(["id"]), text(["method"]) {
        Ok("2.0"), True, Ok(id), _ -> Ok(exchanges.Answer(id, frame))
        Ok("2.0"), True, Error(Nil), _ ->
          Ok(exchanges.Broken("a response id was not a string"))
        Ok("2.0"), False, _, Ok(_) ->
          text(["params", "_meta", "io.modelcontextprotocol/subscriptionId"])
          |> result.map(exchanges.Notification(_, frame))
        Ok("2.0"), False, _, Error(Nil) ->
          Ok(exchanges.Broken("the peer sent a frame without an id or method"))
        _, _, _, _ -> Ok(exchanges.Broken("the peer sent malformed JSON-RPC"))
      }
    }
  }
}

fn parse(frame: BitArray) -> Result(Dynamic, String) {
  use text <- result.try(
    bit_array.to_string(frame) |> result.replace_error("a frame was not UTF-8"),
  )
  json.parse(text, decode.dynamic)
  |> result.replace_error("a frame was not valid JSON")
}
