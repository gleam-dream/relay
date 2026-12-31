//// The HTTP client against a gateway that answers in place of the MCP server.

import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import json/blueprint/codec.{type Codec}
import mist
import relay/client
import relay/testing
import relay/tool

/// Starts a gateway that forwards nothing it could prove: it reports every
/// request on `seen` and answers it with `status` and the `body` it makes of
/// the request's.
fn start_gateway(
  seen: Subject(Nil),
  status: Int,
  body: fn(BitArray) -> String,
) -> Int {
  let ports = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(incoming: Request(mist.Connection)) -> Response(
      mist.ResponseData,
    ) {
      let assert Ok(read) = mist.read_body(incoming, 1_000_000)
      process.send(seen, Nil)
      response.new(status)
      |> response.set_body(mist.Bytes(bytes_tree.from_string(body(read.body))))
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _scheme, _interface) {
      process.send(ports, port)
    })
    |> mist.start
  let assert Ok(port) = process.receive(ports, 2000)
  port
}

fn send_order() -> tool.Definition(String, String) {
  let input: Codec(String) = {
    use <- codec.record
    use value <- codec.field("order", codec.string(), get: fn(value) { value })
    codec.build(value)
  }
  tool.define("send_order", input, codec.string())
}

/// The error of one `send_order` call through a gateway.
fn call_through_gateway(
  status: Int,
  body: fn(BitArray) -> String,
) -> client.Error {
  let seen = process.new_subject()
  let port = start_gateway(seen, status, body)
  let assert Ok(endpoint) =
    client.endpoint("http://127.0.0.1:" <> int.to_string(port) <> "/")
  let assert Ok(peer) = client.http(endpoint) |> client.connect
  let assert Error(error) = client.call(peer, send_order(), "42")
  let assert Ok(Nil) = process.receive(seen, 1000)
  client.close(peer)
  error
}

// The gateway stopped waiting, or lost the server's answer. The server may have
// sent the order, so only a call that is safe to repeat is sent again.
pub fn a_gateway_error_leaves_the_call_in_doubt_test() -> Nil {
  use status <- list.each([500, 502, 504, 524])
  let error = call_through_gateway(status, fn(_) { "upstream request failed" })
  assert client.reason(error) == client.HttpStatus(status, None)
  assert client.evidence(error) == client.MaybeSent
  assert !client.is_retryable(error, idempotent: False)
  assert client.is_retryable(error, idempotent: True)
}

// A JSON-RPC error is the MCP server's own answer, whatever the status is.
pub fn a_json_rpc_error_with_a_server_error_status_is_an_answer_test() -> Nil {
  let error =
    call_through_gateway(500, fn(_) {
      "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}"
    })
  assert client.reason(error)
    == client.RpcError(-32_603, "Internal error", None)
  assert client.evidence(error) == client.Completed
  assert !client.is_retryable(error, idempotent: True)
}

// A result with an error status contradicts itself. Relay does not return the
// result, and says that the server may have done the work.
pub fn a_result_with_a_server_error_status_is_in_doubt_test() -> Nil {
  let error =
    call_through_gateway(500, fn(request) {
      let assert Ok(id) =
        json.parse_bits(request, decode.at(["id"], decode.string))
      json.object([
        #("jsonrpc", json.string("2.0")),
        #("id", json.string(id)),
        #("result", json.object([#("content", json.preprocessed_array([]))])),
      ])
      |> json.to_string
    })
  assert client.reason(error) == client.HttpStatus(500, None)
  assert client.evidence(error) == client.MaybeSent
}

// These statuses refuse the request before any work, so the evidence stays.
pub fn a_status_that_refuses_the_request_is_an_answer_test() -> Nil {
  use #(status, retryable) <- list.each([
    #(400, False),
    #(401, False),
    #(404, False),
    #(429, True),
    #(501, False),
    #(503, True),
    #(505, False),
  ])
  let error = testing.error(client.HttpStatus(status, None))
  assert client.evidence(error) == client.Completed
  assert client.is_retryable(error, idempotent: True) == retryable
  assert client.is_retryable(error, idempotent: False) == retryable
}
