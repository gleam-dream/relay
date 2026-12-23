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
  exchanges.Owner(String, Output)

/// What the process that owns the child's port reports.
pub type Output {
  PortData(BitArray)
  PortExited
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
  subject: Subject(Output),
) -> Result(Pid, String)

@external(erlang, "relay_ffi", "send_stdio_client_command")
fn send_command(port: Pid, bytes: BitArray) -> Nil

@external(erlang, "relay_ffi", "close_stdio_client_port")
fn close_port_owner(port: Pid) -> Nil

/// Starts the child. `command` returns what to launch; the executable is
/// launched directly, never through a shell, with an allow-listed
/// environment and the command's own variables. One call is in flight at a
/// time, and at most `max_pending` wait behind it.
pub fn connect(
  command: fn() -> Command,
  timeout_ms timeout_ms: Int,
  max_frame_bytes max_frame_bytes: Int,
  max_pending max_pending: Int,
) -> Result(Client, Nil) {
  use owner <- result.try(exchanges.start(max_waiting: Some(max_pending)))
  let output = exchanges.input(owner)
  let opened =
    exchanges.attach(owner, timeout_ms, fn() {
      let Command(executable, arguments, environment) = command()
      start_port(executable, arguments, environment, output)
      |> result.map(link(_, max_frame_bytes))
      |> result.replace_error(Nil)
    })
  case opened {
    Ok(Nil) -> Ok(owner)
    Error(Nil) -> {
      exchanges.close(owner)
      Error(Nil)
    }
  }
}

fn link(port: Pid, max_frame_bytes: Int) -> Link(String, Output) {
  exchanges.Link(
    write: fn(_, frame) {
      Ok(send_command(port, bit_array.append(frame, <<"\n">>)))
    },
    cancel: fn(id) { send_command(port, cancellation_frame(id)) },
    close: fn() { close_port_owner(port) },
    reader: reader(new_framer(max_frame_bytes)),
  )
}

fn reader(framer: Framer) -> Reader(String, Output) {
  exchanges.Reader(fn(output) {
    case output {
      PortExited -> #([exchanges.Gone], reader(framer))
      PortData(chunk) -> {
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
      }
    }
  })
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
