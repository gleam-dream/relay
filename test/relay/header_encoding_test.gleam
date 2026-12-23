//// `Mcp-Name` and `Mcp-Method` travel as plain header values, or as the
//// `=?base64?...?=` form when a name is not a safe plain header value.
//// `Mcp-Param-*` headers must match the arguments they mirror.

import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import json/blueprint/codec
import json/blueprint/value
import mist
import relay/client
import relay/content
import relay/http
import relay/resources
import relay/server
import relay/testing
import relay/tool

const spaced = "file:///notes/a%20b.md"

const accented = "memo://caf\u{e9}"

fn catalog() -> server.Server(Nil) {
  let resource = fn(uri) {
    resources.static(uri, "Note", fn(_context, uri) {
      Ok([content.text_resource(uri, "body")])
    })
  }
  server.new([])
  |> server.with_resources([
    resource(spaced),
    resource(accented),
    resource("memo://plain_name"),
    resource("=?base64?x?="),
  ])
}

fn read(uri: String, header: String) -> Response(String) {
  let assert Ok(handler) = http.handler(http.new(catalog()))
  let answer =
    http.handle(
      handler,
      testing.request("resources/read", [#("uri", json.string(uri))])
        |> request.set_header("mcp-name", header),
    )
  http.stop(handler)
  response.set_body(answer, testing.body_text(answer))
}

fn sentinel(text: String) -> String {
  "=?base64?"
  <> bit_array.base64_encode(bit_array.from_string(text), True)
  <> "?="
}

pub fn server_compares_a_plain_name_literally_test() {
  // A URI that itself contains a percent escape is sent as it is.
  let literal = read(spaced, spaced)
  assert literal.status == 200
  assert string.contains(literal.body, "\"result\"")

  // A percent-encoded header is a different value from the body's name.
  let escaped = read("memo://plain_name", "memo://plain%5Fname")
  assert escaped.status == 400
  assert string.contains(escaped.body, "-32020")
}

pub fn server_decodes_the_base64_form_before_comparing_test() {
  let encoded = read(accented, sentinel(accented))
  assert encoded.status == 200
  assert string.contains(encoded.body, "\"result\"")

  // A plain name may also arrive encoded.
  assert read("memo://plain_name", sentinel("memo://plain_name")).status == 200

  let other = read(accented, sentinel("memo://other"))
  assert other.status == 400
  assert string.contains(other.body, "-32020")

  let invalid = read(accented, "=?base64?***?=")
  assert invalid.status == 400
}

pub fn server_compares_the_method_literally_test() {
  let assert Ok(handler) = http.handler(http.new(catalog()))
  let escaped =
    http.handle(
      handler,
      testing.request("resources/list", [])
        |> request.set_header("mcp-method", "resources%2Flist"),
    )
  http.stop(handler)
  assert escaped.status == 400
  assert string.contains(testing.body_text(escaped), "-32020")
}

pub fn testing_request_sends_the_specified_form_test() {
  let header = fn(uri) {
    testing.request("resources/read", [#("uri", json.string(uri))])
    |> request.get_header("mcp-name")
  }
  assert header(spaced) == Ok(spaced)
  assert header(accented) == Ok(sentinel(accented))
}

/// Starts a server that reports each request's `Mcp-Name` header to `seen`
/// and answers with a Relay endpoint.
fn start_recording_server(seen: Subject(String)) -> Int {
  let assert Ok(relay) = http.handler(http.new(catalog()))
  let ports = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(incoming: Request(mist.Connection)) {
      let assert Ok(buffered) = mist.read_body(incoming, 1_000_000)
      let assert Ok(name) = request.get_header(buffered, "mcp-name")
      process.send(seen, name)
      http.handle(relay, buffered) |> response.map(mist.Bytes)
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

pub fn client_sends_a_plain_name_as_it_is_and_encodes_the_rest_test() {
  let seen = process.new_subject()
  let port = start_recording_server(seen)
  let assert Ok(config) =
    client.http("http://127.0.0.1:" <> int.to_string(port) <> "/")
  let assert Ok(peer) = client.connect(config)

  let assert Ok(_) = client.read_resource(peer, spaced)
  assert process.receive(seen, 1000) == Ok(spaced)

  let assert Ok(_) = client.read_resource(peer, accented)
  assert process.receive(seen, 1000) == Ok(sentinel(accented))

  // A plain value shaped like the base64 form is encoded to stay unambiguous.
  let assert Ok(_) = client.read_resource(peer, "=?base64?x?=")
  assert process.receive(seen, 1000) == Ok(sentinel("=?base64?x?="))
  client.close(peer)
}

// --- parameter headers -------------------------------------------------------

fn annotated(kind: String, header: String) -> value.Value {
  value.Object([
    #("type", value.String(kind)),
    #("x-mcp-header", value.String(header)),
  ])
}

fn object_schema(properties: List(#(String, value.Value))) -> value.Value {
  value.Object([
    #("type", value.String("object")),
    #("properties", value.Object(properties)),
  ])
}

// Accepts each annotated argument with any value, or none.
fn any_arguments() -> codec.Codec(Nil) {
  let any = codec.value()
  let none = fn(_) { None }
  use _ <- codec.optional_field("region", any, get: none)
  use _ <- codec.optional_field("count", any, get: none)
  use _ <- codec.optional_field("dry", any, get: none)
  use _ <- codec.optional_field("target", any, get: none)
  codec.success(Nil)
}

// Calls a tool whose schema annotates `region`, `count`, `dry` and the nested
// `target.tenant`. Its handler accepts any arguments.
fn call_annotated(
  arguments: List(#(String, json.Json)),
  headers: List(#(String, String)),
) -> Response(String) {
  let schema =
    object_schema([
      #("region", annotated("string", "Region")),
      #("count", annotated("integer", "Count")),
      #("dry", annotated("boolean", "Dry-Run")),
      #("target", object_schema([#("tenant", annotated("string", "Tenant"))])),
    ])
  let annotated_tool =
    tool.define("annotated", any_arguments(), codec.string())
    |> tool.with_input_schema(schema)
    |> tool.handle(fn(_) { Ok("ran") })
  let assert Ok(handler) = http.handler(http.new(server.new([annotated_tool])))
  let call =
    testing.request("tools/call", [
      #("name", json.string("annotated")),
      #("arguments", json.object(arguments)),
    ])
  let answer =
    http.handle(
      handler,
      list.fold(headers, call, fn(call, header) {
        request.set_header(call, header.0, header.1)
      }),
    )
  http.stop(handler)
  response.set_body(answer, testing.body_text(answer))
}

fn admitted(answer: Response(String)) -> Bool {
  answer.status == 200 && string.contains(answer.body, "\"ran\"")
}

fn mismatched(answer: Response(String)) -> Bool {
  answer.status == 400 && string.contains(answer.body, "-32020")
}

pub fn string_parameter_header_must_match_test() {
  let region = [#("region", json.string("us-west1"))]
  assert admitted(call_annotated(region, [#("mcp-param-region", "us-west1")]))
  assert admitted(
    call_annotated(region, [#("mcp-param-region", sentinel("us-west1"))]),
  )
  assert mismatched(call_annotated(region, [#("mcp-param-region", "eu")]))
  assert mismatched(call_annotated(region, []))
}

pub fn integer_parameter_header_is_compared_as_a_number_test() {
  let count = [#("count", json.int(42))]
  assert admitted(call_annotated(count, [#("mcp-param-count", "42")]))
  assert admitted(call_annotated(count, [#("mcp-param-count", "42.0")]))
  assert admitted(
    call_annotated([#("count", json.int(-7))], [#("mcp-param-count", "-7")]),
  )
  assert mismatched(call_annotated(count, [#("mcp-param-count", "43")]))
  assert mismatched(call_annotated(count, [#("mcp-param-count", "many")]))
  assert mismatched(call_annotated(count, []))
}

pub fn boolean_parameter_header_is_true_or_false_test() {
  let dry = [#("dry", json.bool(True))]
  assert admitted(call_annotated(dry, [#("mcp-param-dry-run", "true")]))
  assert admitted(
    call_annotated([#("dry", json.bool(False))], [
      #("mcp-param-dry-run", "false"),
    ]),
  )
  assert mismatched(call_annotated(dry, [#("mcp-param-dry-run", "false")]))
  assert mismatched(call_annotated(dry, [#("mcp-param-dry-run", "True")]))
  assert mismatched(call_annotated(dry, []))
}

pub fn null_parameter_takes_no_header_test() {
  let null = [#("region", json.null())]
  assert admitted(call_annotated(null, []))
  assert mismatched(call_annotated(null, [#("mcp-param-region", "null")]))
}

pub fn nested_parameter_header_must_match_test() {
  let target = [
    #("target", json.object([#("tenant", json.string("acme"))])),
  ]
  assert admitted(call_annotated(target, [#("mcp-param-tenant", "acme")]))
  assert mismatched(call_annotated(target, [#("mcp-param-tenant", "other")]))
  assert mismatched(call_annotated(target, []))
}

pub fn absent_nested_parameter_takes_no_header_test() {
  assert admitted(call_annotated([], []))
  assert admitted(call_annotated([#("target", json.null())], []))
  assert mismatched(call_annotated([], [#("mcp-param-tenant", "acme")]))
}
