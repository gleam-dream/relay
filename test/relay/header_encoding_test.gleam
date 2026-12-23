//// `Mcp-Name` and `Mcp-Method` travel as plain header values, or as the
//// `=?base64?...?=` form when a name is not a safe plain header value.
//// `Mcp-Param-*` headers must match the arguments they mirror, and the client
//// sends the ones a tool's schema asks for.

import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import json/blueprint/codec
import json/blueprint/number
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

// --- parameter headers from the client ---------------------------------------

fn mirrored_schema() -> value.Value {
  object_schema([
    #("region", annotated("string", "Region")),
    #(
      "note",
      value.Object([
        #("type", value.Array([value.String("string"), value.String("null")])),
        #("x-mcp-header", value.String("Note")),
      ]),
    ),
    #("count", annotated("integer", "Count")),
    #("dry", annotated("boolean", "Dry-Run")),
    #("target", object_schema([#("tenant", annotated("string", "Tenant"))])),
    #("plain", value.Object([#("type", value.String("string"))])),
  ])
}

// An object codec that keeps the arguments exactly as they are.
fn raw_object() -> codec.Codec(value.Value) {
  codec.custom(
    encode: Ok,
    decode: Ok,
    schema: option.from_result(codec.schema(codec.success(Nil))),
    placeholder: value.Object([]),
  )
}

fn mirrored_definition(
  schema: value.Value,
) -> tool.Definition(value.Value, String) {
  tool.define("mirrored", raw_object(), codec.string())
  |> tool.with_input_schema(schema)
}

/// Runs `use_peer` with a client of a Relay endpoint that serves one tool with
/// this schema. Each `tools/call` reports its `Mcp-Param-*` headers to `seen`.
fn with_mirroring_peer(
  schema: value.Value,
  configure: fn(client.Config) -> client.Config,
  use_peer: fn(client.Client, Subject(List(#(String, String)))) -> Nil,
) -> Nil {
  let definition = mirrored_definition(schema)
  let paused =
    tool.define("paused", raw_object(), codec.string())
    |> tool.with_input_schema(schema)
    |> tool.handle_call(fn(call, _) {
      case dict.is_empty(tool.input_responses(call)) {
        True ->
          Ok(
            tool.request_input(
              dict.from_list([
                #(
                  "confirm",
                  tool.InputRequest(tool.Elicitation, value.Object([])),
                ),
              ]),
            ),
          )
        False -> Ok(tool.complete("resumed"))
      }
    })
  let assert Ok(relay) =
    http.handler(
      http.new(
        server.new([definition |> tool.handle(fn(_) { Ok("ran") }), paused]),
      ),
    )
  let seen = process.new_subject()
  let ports = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(incoming: Request(mist.Connection)) {
      let assert Ok(buffered) = mist.read_body(incoming, 1_000_000)
      case request.get_header(buffered, "mcp-method") {
        Ok("tools/call") ->
          process.send(
            seen,
            list.filter(buffered.headers, fn(header) {
              string.starts_with(header.0, "mcp-param-")
            })
              |> list.sort(fn(a, b) { string.compare(a.0, b.0) }),
          )
        _ -> Nil
      }
      http.handle(relay, buffered) |> response.map(mist.Bytes)
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _scheme, _interface) {
      process.send(ports, port)
    })
    |> mist.start
  let assert Ok(port) = process.receive(ports, 2000)
  let assert Ok(config) =
    client.http("http://127.0.0.1:" <> int.to_string(port) <> "/")
  let assert Ok(peer) = client.connect(configure(config))
  use_peer(peer, seen)
  client.close(peer)
  http.stop(relay)
}

fn unchanged(config: client.Config) -> client.Config {
  config
}

fn integer(value: Int) -> value.Value {
  let assert Ok(number) = number.from_int(value)
  value.Number(number)
}

fn ran(outcome: Result(client.ToolResult(output), client.Error)) -> Bool {
  case outcome {
    Ok(client.Succeeded(..)) -> True
    _ -> False
  }
}

pub fn client_headers_are_admitted_by_the_endpoint_test() {
  use peer, seen <- with_mirroring_peer(mirrored_schema(), unchanged)
  let call = fn(arguments) {
    let outcome =
      client.call(
        peer,
        mirrored_definition(mirrored_schema()),
        value.Object(arguments),
      )
    assert ran(outcome)
    let assert Ok(headers) = process.receive(seen, 1000)
    headers
  }

  assert call([#("region", value.String("us west 1"))])
    == [#("mcp-param-region", "us west 1")]
  assert call([#("region", value.String(""))]) == [#("mcp-param-region", "")]
  list.each(
    ["日本語", " padded ", "a\r\nb: c", "\tindented", "=?base64?x?=", "del\u{7f}"],
    fn(text) {
      assert call([#("region", value.String(text))])
        == [#("mcp-param-region", sentinel(text))]
    },
  )

  assert call([#("count", integer(42))]) == [#("mcp-param-count", "42")]
  assert call([#("count", integer(-1000))]) == [#("mcp-param-count", "-1000")]
  assert call([#("count", integer(9_007_199_254_740_991))])
    == [#("mcp-param-count", "9007199254740991")]
  assert call([#("dry", value.Bool(True))]) == [#("mcp-param-dry-run", "true")]
  assert call([#("dry", value.Bool(False))])
    == [#("mcp-param-dry-run", "false")]

  // A nullable string is mirrored when it has a value, and only then.
  assert call([#("note", value.String("hi"))]) == [#("mcp-param-note", "hi")]
  assert call([#("note", value.Null)]) == []

  assert call([
      #("plain", value.String("not mirrored")),
      #("target", value.Object([#("tenant", value.String("acme"))])),
    ])
    == [#("mcp-param-tenant", "acme")]
  assert call([]) == []
}

pub fn client_mirrors_the_arguments_of_a_discovered_tool_test() {
  use peer, seen <- with_mirroring_peer(mirrored_schema(), unchanged)
  let assert Ok(tools) = client.list_tools(peer)
  let assert Ok(declaration) =
    list.find(tools, fn(found) { found.name == "mirrored" })
  assert ran(client.call_discovered(
    peer,
    declaration,
    value.Object([#("region", value.String("eu"))]),
  ))
  assert process.receive(seen, 1000) == Ok([#("mcp-param-region", "eu")])
}

pub fn client_repeats_parameter_headers_when_it_resumes_test() {
  use peer, seen <- with_mirroring_peer(
    mirrored_schema(),
    client.with_input_methods(_, [tool.Elicitation]),
  )
  let paused =
    tool.define("paused", raw_object(), codec.string())
    |> tool.with_input_schema(mirrored_schema())
  let assert Ok(client.InputRequired(continuation, _)) =
    client.call(peer, paused, value.Object([#("region", value.String("eu"))]))
  assert process.receive(seen, 1000) == Ok([#("mcp-param-region", "eu")])
  assert ran(client.resume(
    continuation,
    dict.from_list([#("confirm", json.object([]))]),
  ))
  assert process.receive(seen, 1000) == Ok([#("mcp-param-region", "eu")])
}

pub fn client_refuses_an_integer_no_header_may_carry_test() {
  use peer, seen <- with_mirroring_peer(mirrored_schema(), unchanged)
  let assert Error(error) =
    client.call(
      peer,
      mirrored_definition(mirrored_schema()),
      value.Object([#("count", integer(9_007_199_254_740_992))]),
    )
  let assert client.InvalidArguments(_) = client.reason(error)
  assert process.receive(seen, 100) == Error(Nil)
}

pub fn caller_headers_replace_parameter_headers_test() {
  use peer, seen <- with_mirroring_peer(
    mirrored_schema(),
    client.with_headers(_, fn() { [#("mcp-param-region", "us")] }),
  )
  let _ =
    client.call(
      peer,
      mirrored_definition(mirrored_schema()),
      value.Object([#("region", value.String("eu"))]),
    )
  assert process.receive(seen, 1000) == Ok([#("mcp-param-region", "us")])
}

// --- tools whose annotations MCP does not allow ------------------------------

fn one(property: value.Value) -> value.Value {
  object_schema([#("field", property)])
}

fn noted(members: List(#(String, value.Value))) -> value.Value {
  value.Object([#("x-mcp-header", value.String("Field")), ..members])
}

fn typed(kind: String) -> value.Value {
  value.Object([#("type", value.String(kind))])
}

fn types(kinds: List(String)) -> #(String, value.Value) {
  #("type", value.Array(list.map(kinds, value.String)))
}

fn beside(
  schema: value.Value,
  members: List(#(String, value.Value)),
) -> value.Value {
  let assert value.Object(found) = schema
  value.Object(list.append(found, members))
}

fn valid_schemas() -> List(#(String, value.Value)) {
  let assert Ok(nullable) = codec.schema(codec.nullable(codec.string()))
  let assert value.Object(nullable) = codec.schema_value(nullable)
  let plain = object_schema([#("field", typed("string"))])
  [
    #("none", plain),
    #("string", one(annotated("string", "Field"))),
    #("integer", one(annotated("integer", "Field"))),
    #("boolean", one(annotated("boolean", "Field"))),
    #("symbols", one(annotated("string", "A-1_b.c!#$%&'*+^`|~"))),
    #("standard_name", one(annotated("string", "Method"))),
    #("nullable_string", one(noted([types(["string", "null"])]))),
    #("nullable_integer", one(noted([types(["null", "integer"])]))),
    // How Relay's own codecs write a nullable string.
    #("nullable_codec", one(noted(nullable))),
    #("primitives", one(noted([types(["string", "integer", "boolean"])]))),
    // Nothing here says that the value is not a primitive.
    #("untyped", one(noted([]))),
    #("enum", one(noted([#("enum", value.Array([value.String("eu")]))]))),
    #(
      "reference",
      one(noted([#("$ref", value.String("#/$defs/region"))]))
        |> beside([#("$defs", value.Object([#("region", typed("string"))]))]),
    ),
    #(
      "nullable_reference",
      one(
        noted([
          #(
            "anyOf",
            value.Array([
              typed("null"),
              value.Object([#("$ref", value.String("#/$defs/region"))]),
            ]),
          ),
        ]),
      ),
    ),
    #("nested", one(one(one(annotated("string", "Field"))))),
    #(
      "distinct",
      object_schema([
        #("a", annotated("string", "A")),
        #("b", annotated("string", "B")),
      ]),
    ),
    // A parameter that has the annotation's name, and plain data that looks
    // like an annotated schema.
    #("parameter_name", object_schema([#("x-mcp-header", typed("number"))])),
    #(
      "data",
      one(
        value.Object([
          #("type", value.String("object")),
          #("default", annotated("number", "")),
          #("examples", value.Array([annotated("number", "")])),
        ]),
      ),
    ),
  ]
}

fn invalid_schemas() -> List(#(String, value.Value)) {
  let within = fn(keyword, schema) { one(value.Object([#(keyword, schema)])) }
  let ok = annotated("string", "Field")
  [
    #("empty_name", one(annotated("string", ""))),
    #("space", one(annotated("string", "My Region"))),
    #("colon", one(annotated("string", "Region:Primary"))),
    #("non_ascii", one(annotated("string", "R\u{e9}gion"))),
    #("control", one(annotated("string", "Region\t1"))),
    #("line_break", one(annotated("string", "Region\r\nX: y"))),
    #("not_text", one(value.Object([#("x-mcp-header", value.Bool(True))]))),
    #(
      "duplicate",
      object_schema([
        #("a", annotated("string", "Same")),
        #("b", annotated("string", "SAME")),
      ]),
    ),
    #(
      "duplicate_nested",
      object_schema([
        #("a", annotated("string", "Same")),
        #("b", one(annotated("string", "Same"))),
      ]),
    ),
    #("number", one(annotated("number", "Field"))),
    #("nullable_number", one(noted([types(["number", "null"])]))),
    #(
      "number_alternative",
      one(noted([#("anyOf", value.Array([typed("null"), typed("number")]))])),
    ),
    #("object", one(annotated("object", "Field"))),
    #("array", one(annotated("array", "Field"))),
    #("null", one(annotated("null", "Field"))),
    #(
      "root",
      one(typed("string")) |> beside([#("x-mcp-header", value.String("Root"))]),
    ),
    #("items", within("items", ok)),
    #("items_property", within("items", one(ok))),
    #("prefix_items", within("prefixItems", value.Array([ok]))),
    #("any_of", within("anyOf", value.Array([one(ok)]))),
    #("one_of", within("oneOf", value.Array([one(ok)]))),
    #(
      "all_of",
      one(typed("string")) |> beside([#("allOf", value.Array([one(ok)]))]),
    ),
    #("not", within("not", ok)),
    #("then", within("then", one(ok))),
    #("additional", within("additionalProperties", ok)),
    #("pattern", within("patternProperties", value.Object([#("^a", ok)]))),
    #(
      "definition",
      one(typed("string")) |> beside([#("$defs", value.Object([#("a", ok)]))]),
    ),
  ]
}

fn tool_with(
  entry: #(String, value.Value),
) -> tool.Definition(value.Value, String) {
  tool.define(entry.0, raw_object(), codec.string())
  |> tool.with_input_schema(entry.1)
}

// A declaration as another server may publish it: nobody checked its schema.
fn declaration_of(entry: #(String, value.Value)) -> tool.Declaration {
  let plain = tool.define(entry.0, raw_object(), codec.string())
  tool.Declaration(..tool.declaration(plain), input_schema: entry.1)
}

fn all_schemas() -> List(#(String, value.Value)) {
  list.append(invalid_schemas(), valid_schemas())
}

fn unmarked_server() -> server.Server(Nil) {
  all_schemas()
  |> list.map(fn(entry) {
    tool.define(entry.0, raw_object(), codec.string())
    |> tool.handle(fn(_) { Ok("ran") })
  })
  |> server.new
}

fn names(entries: List(#(String, value.Value))) -> List(String) {
  list.map(entries, fn(entry) { entry.0 }) |> list.sort(string.compare)
}

fn listed(peer: client.Client) -> List(String) {
  let assert Ok(tools) = client.list_tools(peer)
  list.map(tools, fn(found) { found.name }) |> list.sort(string.compare)
}

// A server that is not Relay's: it lists every schema above as it is and runs
// each tool without looking at a header.
fn over_http(use_peer: fn(client.Client) -> Nil) -> Nil {
  let assert Ok(relay) = http.handler(http.new(unmarked_server()))
  let ports = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(incoming: Request(mist.Connection)) {
      let assert Ok(buffered) = mist.read_body(incoming, 1_000_000)
      case request.get_header(buffered, "mcp-method") {
        Ok("tools/list") -> foreign_listing(buffered.body)
        _ -> http.handle(relay, buffered)
      }
      |> response.map(mist.Bytes)
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _scheme, _interface) {
      process.send(ports, port)
    })
    |> mist.start
  let assert Ok(port) = process.receive(ports, 2000)
  let assert Ok(config) =
    client.http("http://127.0.0.1:" <> int.to_string(port) <> "/")
  let assert Ok(peer) = client.connect(config)
  use_peer(peer)
  client.close(peer)
  http.stop(relay)
}

fn foreign_listing(body: BitArray) -> Response(bytes_tree.BytesTree) {
  let assert Ok(id) = json.parse_bits(body, decode.at(["id"], decode.string))
  let tools =
    list.map(all_schemas(), fn(entry) {
      "{\"name\":\""
      <> entry.0
      <> "\",\"inputSchema\":"
      <> value.to_string(entry.1)
      <> "}"
    })
  let answer =
    "{\"jsonrpc\":\"2.0\",\"id\":\""
    <> id
    <> "\",\"result\":{\"resultType\":\"complete\",\"ttlMs\":0,"
    <> "\"cacheScope\":\"private\",\"tools\":["
    <> string.join(tools, ",")
    <> "]}}"
  response.new(200)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(bytes_tree.from_string(answer))
}

pub fn a_definition_refuses_an_annotation_that_mcp_does_not_allow_test() {
  list.each(invalid_schemas(), fn(entry) {
    let assert Error(_) = rescue(fn() { tool_with(entry) }) as entry.0
    Nil
  })
  list.each(valid_schemas(), fn(entry) {
    let definition = tool_with(entry)
    assert tool.declaration(definition).input_schema == entry.1 as entry.0
  })
}

pub fn http_listing_hides_only_tools_with_invalid_annotations_test() {
  use peer <- over_http
  assert listed(peer) == names(valid_schemas())
  // The raw listing still shows every tool the server sent.
  let assert Ok(raw) = client.list_raw(peer, "tools/list", "tools")
  assert list.length(raw)
    == list.length(valid_schemas()) + list.length(invalid_schemas())
}

pub fn http_calls_refuse_only_tools_with_invalid_annotations_test() {
  use peer <- over_http
  let nothing = value.Object([])
  list.each(valid_schemas(), fn(entry) {
    assert ran(client.call(peer, tool_with(entry), nothing)) as entry.0
    assert ran(client.call_discovered(peer, declaration_of(entry), nothing))
      as entry.0
  })
  list.each(invalid_schemas(), fn(entry) {
    let assert Error(discovered) =
      client.call_discovered(peer, declaration_of(entry), nothing)
      as entry.0
    let assert client.InvalidArguments(_) = client.reason(discovered) as entry.0
  })
}

pub fn a_refused_tool_is_never_sent_test() {
  use peer, seen <- with_mirroring_peer(mirrored_schema(), unchanged)
  let refused = declaration_of(#("mirrored", one(annotated("number", "Ratio"))))
  let assert Error(error) =
    client.call_discovered(peer, refused, value.Object([]))
  let assert client.InvalidArguments(_) = client.reason(error)
  assert process.receive(seen, 100) == Error(Nil)
}

pub fn client_refuses_a_value_that_has_no_header_form_test() {
  use peer, seen <- with_mirroring_peer(mirrored_schema(), unchanged)
  let assert Ok(half) = number.parse("0.5", number.default_limits())
  list.each([value.Number(half), value.Array([]), value.Object([])], fn(count) {
    let assert Error(error) =
      client.call(
        peer,
        mirrored_definition(mirrored_schema()),
        value.Object([#("count", count)]),
      )
    let assert client.InvalidArguments(_) = client.reason(error)
  })
  assert process.receive(seen, 100) == Error(Nil)
}

pub fn in_process_client_ignores_annotations_test() {
  let peer = testing.connect(unmarked_server(), Nil)
  list.each(invalid_schemas(), fn(entry) {
    assert ran(client.call_discovered(
      peer,
      declaration_of(entry),
      value.Object([]),
    ))
      as entry.0
  })
  client.close(peer)
}

const stdio_peer =
  "
import json, sys
schema = {'type': 'object', 'properties': {'ratio': {'type': 'number', 'x-mcp-header': 'Ratio'}}}
for line in sys.stdin:
    request = json.loads(line)
    result = {'resultType': 'complete', 'ttlMs': 0, 'cacheScope': 'private'}
    if request['method'] == 'tools/list':
        result['tools'] = [{'name': 'ratio', 'inputSchema': schema}]
    else:
        result['content'] = []
    print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
"

pub fn stdio_client_ignores_annotations_test() {
  let assert Ok(peer) =
    client.stdio("python3", ["-c", stdio_peer]) |> client.connect
  let assert Ok([found]) = client.list_tools(peer)
  assert found.name == "ratio"
  assert ran(client.call_discovered(peer, found, value.Object([])))
  client.close(peer)
}

// --- annotating a definition -------------------------------------------------

type Order {
  Order(region: String, count: Option(Int), dry: Option(Bool), tenant: String)
}

fn order_codec() -> codec.Codec(Order) {
  use region <- codec.field("region", codec.string(), get: fn(o: Order) {
    o.region
  })
  use count <- codec.optional_field("count", codec.int(), get: fn(o: Order) {
    o.count
  })
  use dry <- codec.field("dry", codec.nullable(codec.bool()), get: fn(o: Order) {
    o.dry
  })
  use tenant <- codec.field(
    "target",
    {
      use tenant <- codec.field("tenant", codec.string(), get: fn(t) { t })
      codec.success(tenant)
    },
    get: fn(o: Order) { o.tenant },
  )
  codec.success(Order(region:, count:, dry:, tenant:))
}

fn order() -> tool.Definition(Order, String) {
  tool.define("order", order_codec(), codec.string())
}

fn annotated_order() -> tool.Definition(Order, String) {
  order()
  |> tool.with_parameter_header(at: ["region"], header: "Region")
  |> tool.with_parameter_header(at: ["count"], header: "Count")
  |> tool.with_parameter_header(at: ["dry"], header: "Dry-Run")
  |> tool.with_parameter_header(at: ["target", "tenant"], header: "Tenant")
}

/// The annotated definition is all that a server and a client need: the
/// headers go out, the endpoint checks them, and the codec still decodes.
pub fn an_annotated_definition_works_over_http_test() {
  let served =
    tool.handle(annotated_order(), fn(order) { Ok(string.inspect(order)) })
  let assert Ok(listener) = http.start(http.new(server.new([served])))
  let assert Ok(config) =
    client.http(
      "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/",
    )
  let assert Ok(peer) = client.connect(config)
  list.each(
    [
      Order("eu", Some(3), Some(True), "acme"),
      Order("日本語", None, None, "acme"),
    ],
    fn(order) {
      let assert Ok(client.Succeeded(found, _)) =
        client.call(peer, annotated_order(), order)
      assert found == string.inspect(order)
    },
  )
  // A client whose definition lacks the annotations sends no headers.
  let assert Error(refused) =
    client.call(peer, order(), Order("eu", None, None, "acme"))
  let assert client.RpcError(-32_020, _, _) = client.reason(refused)
  client.close(peer)
  http.stop(listener)
}

pub fn an_annotation_changes_only_its_property_test() {
  let annotate = fn(definition, header) {
    tool.with_parameter_header(definition, at: ["target", "tenant"], header:)
  }
  let published = fn(definition) {
    value.to_string(tool.declaration(definition).input_schema)
  }
  let once = published(annotate(order(), "Tenant"))
  assert string.replace(once, ",\"x-mcp-header\":\"Tenant\"", "")
    == published(order())
  assert once != published(order())
  // Setting it again replaces the name.
  assert order() |> annotate("Old") |> annotate("Tenant") |> published == once
}

@external(erlang, "relay_ffi", "rescue_run")
fn rescue(f: fn() -> a) -> Result(a, String)

pub fn an_annotation_that_mcp_does_not_allow_panics_test() {
  let ratio =
    tool.define(
      "ratio",
      {
        use ratio <- codec.field("ratio", codec.float(), get: fn(r) { r })
        codec.success(ratio)
      },
      codec.string(),
    )
  let assert Error(_) =
    rescue(fn() {
      tool.with_parameter_header(ratio, at: ["ratio"], header: "Ratio")
    })
  list.each(
    [
      #([], "Region"),
      #(["missing"], "Region"),
      #(["target", "missing"], "Region"),
      #(["region", "deeper"], "Region"),
      #(["target"], "Target"),
      #(["region"], ""),
      #(["region"], "My Region"),
      // `count` already uses this name, whatever its case.
      #(["region"], "COUNT"),
    ],
    fn(entry) {
      let assert Error(_) =
        rescue(fn() {
          order()
          |> tool.with_parameter_header(at: ["count"], header: "Count")
          |> tool.with_parameter_header(at: entry.0, header: entry.1)
        })
        as string.inspect(entry)
    },
  )
}

/// The type behind a reference is unknown here, so a call could fail later.
pub fn an_annotation_on_a_reference_panics_test() {
  let reference = value.Object([#("$ref", value.String("#/$defs/region"))])
  list.each(
    [
      reference,
      value.Object([
        #(
          "anyOf",
          value.Array([
            reference,
            value.Object([#("type", value.String("null"))]),
          ]),
        ),
      ]),
    ],
    fn(region) {
      let definition =
        order()
        |> tool.with_input_schema(
          value.Object([
            #("type", value.String("object")),
            #("properties", value.Object([#("region", region)])),
          ]),
        )
      let assert Error(_) =
        rescue(fn() {
          tool.with_parameter_header(
            definition,
            at: ["region"],
            header: "Region",
          )
        })
      Nil
    },
  )
}
