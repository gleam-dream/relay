import gleam/dict
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import http_gun
import http_gun/cancellation
import http_gun/config as gun_config
import http_gun/deadline
import http_gun/destination
import http_gun/testing as gun_testing
import json/blueprint/codec.{type Codec}
import json/blueprint/number
import json/blueprint/value
import relay/authorization
import relay/client
import relay/completion
import relay/content
import relay/http
import relay/prompts
import relay/reason_support
import relay/resources
import relay/server
import relay/subscriptions
import relay/telemetry
import relay/test_codec
import relay/testing
import relay/tool
import sinal
import sinal/correlation

@external(erlang, "relay_http_ffi", "disconnect_after_first_sse_event")
fn disconnect_after_first_sse_event(
  port: Int,
  method: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> Result(Int, String)

@external(erlang, "relay_http_ffi", "keepalive_before_notification_server")
fn keepalive_before_notification_server(gap_ms: Int) -> Int

@external(erlang, "relay_ffi", "monotonic_time_ms")
fn monotonic_ms() -> Int

// --- fixtures ----------------------------------------------------------------

fn property(name: String, inner: Codec(a)) -> Codec(a) {
  use <- codec.record
  use value <- codec.field(name, inner, get: fn(value) { value })
  codec.build(value)
}

fn named_input() -> Codec(String) {
  property("name", codec.string())
}

fn echo_definition() -> tool.Definition(String, String) {
  tool.define("echo", named_input(), codec.string())
}

fn fail_definition() -> tool.Definition(String, String) {
  tool.define("fail", named_input(), codec.string())
}

fn default_error_definition() -> tool.Definition(String, String) {
  tool.define("default_error", named_input(), codec.string())
}

fn say_definition() -> tool.Definition(String, List(content.ContentBlock)) {
  tool.define_content("say", named_input())
}

fn rich_definition() -> tool.Definition(String, List(content.ContentBlock)) {
  tool.define_content("rich", named_input())
}

fn exact_definition() -> tool.Definition(number.Number, number.Number) {
  tool.define("exact", property("value", codec.number()), codec.number())
}

fn slow_definition() -> tool.Definition(String, String) {
  tool.define("slow", named_input(), codec.string())
}

fn fail_error_codec() -> Codec(#(String, String)) {
  use <- codec.record
  use code <- codec.field("code", codec.string(), get: fn(error) { error.0 })
  use message <- codec.field("message", codec.string(), get: fn(error) {
    error.1
  })
  codec.build(fn(row) { #(code(row), message(row)) })
}

fn rich_annotations() -> content.Annotations {
  content.Annotations(
    audience: [content.UserRole, content.AssistantRole],
    priority: Some(0.75),
    last_modified: None,
  )
}

fn rich_blocks() -> List(content.ContentBlock) {
  [
    content.image(<<"hello">>, "image/png")
      |> content.with_annotations(rich_annotations()),
    content.audio(<<1, 2, 3>>, "audio/wav"),
    content.resource_link("https://example.test/resource", "linked"),
    content.embedded(
      content.TextResourceContents(
        uri: "file:///embedded",
        text: "embedded text",
        mime_type: Some("text/plain"),
        meta: [],
      ),
    ),
  ]
}

// A tool that waits for its cancellation and reports it to `observed`.
fn slow_tool(observed: Subject(String)) -> tool.Tool(context) {
  slow_definition()
  |> tool.handle_call(fn(call, _name) {
    case process.selector_receive(tool.cancelled(call), 3000) {
      Ok(Nil) -> {
        process.send(observed, "cancelled")
        Ok(tool.complete("cancelled"))
      }
      Error(Nil) -> Ok(tool.complete("finished"))
    }
  })
}

fn local_tools(observed: Subject(String)) -> List(tool.Tool(context)) {
  [
    echo_definition() |> tool.handle(fn(name) { Ok("hello " <> name) }),
    fail_definition()
      |> tool.handle_with_error_renderer(
        fn(_name) {
          Error(#("not_found", "The requested record is unavailable."))
        },
        fn(error) {
          let assert Ok(text) = codec.encode_json(fail_error_codec(), error)
          tool.error_message(text)
        },
      ),
    default_error_definition()
      |> tool.handle(fn(_name) { Error("private secret") }),
    say_definition()
      |> tool.handle(fn(_name) { Ok([content.text("content-only reply")]) }),
    rich_definition() |> tool.handle(fn(_name) { Ok(rich_blocks()) }),
    exact_definition() |> tool.handle(Ok),
    slow_tool(observed),
    ..many_named_tools(101)
  ]
}

fn many_named_tools(count: Int) -> List(tool.Tool(context)) {
  case count <= 0 {
    True -> []
    False -> [
      tool.define(
        "list-" <> int.to_string(count),
        named_input(),
        codec.string(),
      )
        |> tool.handle(Ok),
      ..many_named_tools(count - 1)
    ]
  }
}

fn local_server(observed: Subject(String)) -> server.Server(context) {
  let readable =
    resources.static("memory://client-note", "client note", fn(_context, uri) {
      Ok([
        content.TextResourceContents(
          uri,
          "client resource",
          Some("text/plain"),
          [],
        ),
      ])
    })
  let template =
    resources.template(
      "memory://client/{name}",
      "client resource template",
      fn(_context, uri) {
        Ok([
          content.TextResourceContents(
            uri,
            "template resource",
            Some("text/plain"),
            [],
          ),
        ])
      },
    )
  let prompt =
    prompts.prompt("client-prompt", [], fn(_context, _arguments) {
      Ok(
        prompts.PromptResult(
          Some("client prompt"),
          [prompts.user_message("greeting")],
          [],
        ),
      )
    })
  let completer =
    completion.completion(fn(_context, request: completion.Request) {
      Ok(completion.Values([request.value <> "-next"], Some(1), Some(False)))
    })
  server.new(local_tools(observed))
  |> server.with_resources([readable, template])
  |> server.with_prompts([prompt])
  |> server.with_completion(completer)
}

fn start_http(service: server.Server(Nil)) -> #(http.Handler(Nil), String) {
  let assert Ok(handler) = http.start(http.new(service))
  #(handler, url_of(handler))
}

fn start_http_with(config: http.Config(Nil)) -> #(http.Handler(Nil), String) {
  let assert Ok(handler) = http.start(config)
  #(handler, url_of(handler))
}

fn url_of(handler: http.Handler(context)) -> String {
  "http://127.0.0.1:" <> int.to_string(http.port(handler)) <> "/"
}

fn connect_url(url: String) -> client.Client {
  let assert Ok(endpoint) = client.endpoint(url)
  let assert Ok(peer) = client.connect(client.http(endpoint))
  peer
}

@external(erlang, "relay_ffi", "mailbox_size")
fn mailbox_size(pid: process.Pid) -> Int

fn runner() -> client.Command {
  client.command("./test/fixtures/stdio/relay-stdio", [])
}

fn connect_runner() -> client.Client {
  let assert Ok(peer) = client.connect(client.stdio(runner()))
  peer
}

// A stdio peer that answers every request with this result object.
fn answering_peer(result: String) -> client.Config {
  client.command("python3", [
    "-c",
    "import json, sys\nfor line in sys.stdin:\n    request = json.loads(line)\n    if 'id' in request:\n        print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': json.loads(sys.argv[1])}), flush=True)\n",
    result,
  ])
  |> client.stdio
}

fn runner_property_definition(
  name: String,
  key: String,
) -> tool.Definition(Int, String) {
  tool.define(name, property(key, codec.int()), codec.string())
}

// --- errors ------------------------------------------------------------------

pub fn error_classification_test() {
  let assert client.Configuration =
    client.kind(testing.error(client.InvalidConfig(client.Url)))
  let assert client.Unreachable =
    client.kind(testing.error(client.ConnectFailed))
  let assert client.Unreachable =
    client.kind(testing.error(client.ConnectionClosed(client.MaybeSent)))
  let assert client.Timeout =
    client.kind(testing.error(client.TimedOut(client.MaybeSent)))
  let assert client.Cancellation =
    client.kind(testing.error(client.Cancelled(client.NotSent)))
  let assert client.Overloaded =
    client.kind(testing.error(client.TooManyPendingCalls(1)))
  let assert client.Rejected =
    client.kind(testing.error(client.HttpStatus(401, None)))
  let assert client.Protocol =
    client.kind(testing.error(client.RpcError(-32_602, "x", None)))
  let assert client.Protocol =
    client.kind(testing.error(client.UnsupportedVersion([])))
  let assert client.InvalidInput =
    client.kind(testing.error(client.InvalidInputResponses))
  let assert client.TooLarge =
    client.kind(testing.error(client.ListingLimitExceeded(3)))

  let assert client.NotSent =
    client.evidence(testing.error(client.ConnectFailed))
  let assert client.NotSent =
    client.evidence(testing.error(client.InvalidArguments("x")))
  let assert client.MaybeSent =
    client.evidence(testing.error(client.TimedOut(client.MaybeSent)))
  let assert client.MaybeSent =
    client.evidence(testing.error(client.ResponseTooLarge(8)))
  let assert client.Completed =
    client.evidence(testing.error(client.HttpStatus(404, None)))
  let assert client.Completed =
    client.evidence(testing.error(client.RpcError(-32_602, "x", None)))

  let assert True =
    client.is_retryable(testing.error(client.ConnectFailed), idempotent: False)
  let assert False =
    client.is_retryable(
      testing.error(client.TimedOut(client.MaybeSent)),
      idempotent: False,
    )
  let assert True =
    client.is_retryable(
      testing.error(client.TimedOut(client.MaybeSent)),
      idempotent: True,
    )
  let assert True =
    client.is_retryable(
      testing.error(client.TooManyPendingCalls(1)),
      idempotent: False,
    )
  let assert True =
    client.is_retryable(
      testing.error(client.HttpStatus(503, None)),
      idempotent: False,
    )
  let assert True =
    client.is_retryable(
      testing.error(client.HttpStatus(429, None)),
      idempotent: False,
    )
  let assert False =
    client.is_retryable(
      testing.error(client.HttpStatus(401, None)),
      idempotent: True,
    )
  let assert False =
    client.is_retryable(
      testing.error(client.RpcError(-32_602, "x", None)),
      idempotent: True,
    )

  // The client has ended, so no evidence and no promise makes a retry succeed.
  list.each([client.NotSent, client.MaybeSent, client.Completed], fn(sent) {
    let passed = testing.error(client.DeadlinePassed(sent))
    let closed = testing.error(client.ClientClosed(sent))
    assert client.kind(passed) == client.Timeout
    assert client.kind(closed) == client.Unreachable
    assert client.evidence(passed) == sent
    assert client.evidence(closed) == sent
    list.each(
      [passed, closed, testing.error(client.Cancelled(sent))],
      fn(error) {
        assert !client.is_retryable(error, idempotent: True)
        assert !client.is_retryable(error, idempotent: False)
      },
    )
  })
  assert client.is_retryable(
    testing.error(client.TimedOut(client.NotSent)),
    idempotent: False,
  )
  assert client.is_retryable(
    testing.error(client.ConnectionClosed(client.NotSent)),
    idempotent: False,
  )
  assert !client.is_retryable(
    testing.error(client.ConnectionClosed(client.Completed)),
    idempotent: True,
  )

  assert client.name(testing.error(client.DeadlinePassed(client.NotSent)))
    == "deadline_passed.not_sent"
  assert client.name(testing.error(client.ClientClosed(client.Completed)))
    == "client_closed.completed"
  let assert "timed_out.maybe_sent" =
    client.name(testing.error(client.TimedOut(client.MaybeSent)))
  let assert "connection_closed.not_sent" =
    client.name(testing.error(client.ConnectionClosed(client.NotSent)))
  let assert "http_status.401" =
    client.name(testing.error(client.HttpStatus(401, None)))
  let assert "rpc_error.-32602" =
    client.name(testing.error(client.RpcError(-32_602, "x", None)))
  let assert "connect_failed" = client.name(testing.error(client.ConnectFailed))

  let assert "the MCP server answered HTTP 401" =
    client.describe_error(testing.error(client.HttpStatus(401, Some("Bearer"))))
  let assert "the MCP server answered JSON-RPC error -32602: Invalid params" =
    client.describe_error(
      testing.error(client.RpcError(-32_602, "Invalid params", None)),
    )
  let assert "invalid Relay client setting: the URL" =
    client.describe_error(testing.error(client.InvalidConfig(client.Url)))
}

pub fn unreachable_http_server_fails_on_first_call_test() {
  // Connecting is lazy: the unreachable port fails on the first call.
  let peer = connect_url("http://127.0.0.1:1/")
  let assert Error(error) = client.discover(peer)
  let assert client.ConnectFailed = client.reason(error)
  let assert client.NotSent = client.evidence(error)
  let assert client.Unreachable = client.kind(error)
  let assert True = client.is_retryable(error, idempotent: False)
  client.close(peer)
}

pub fn protected_server_answers_401_with_its_challenge_test() {
  let assert Ok(resource) =
    authorization.protected_resource("https://mcp.example.test/mcp")
  let protection = authorization.protection(resource, [])
  let verifier =
    testing.verifier([
      #(
        "good",
        authorization.attestation("ada", ["https://mcp.example.test/mcp"], []),
      ),
    ])
  let assert Ok(handler) =
    http.start(
      http.new_protected(
        server.new([echo_definition() |> tool.handle(fn(n) { Ok("hi " <> n) })]),
        verifier,
        protection,
        fn(_request, grant) { Ok(authorization.grant_principal(grant)) },
      ),
    )
  let url = url_of(handler)

  // No token: 401 with the RFC 9728 metadata challenge.
  let anonymous = connect_url(url)
  let assert Error(client.HttpStatus(401, Some(challenge))) =
    client.discover(anonymous) |> reason_support.of
  let assert True = string.starts_with(challenge, "Bearer ")
  let assert True = string.contains(challenge, "resource_metadata=")
  client.close(anonymous)

  // A good token gets through.
  let assert Ok(endpoint) = client.endpoint(url)
  let assert Ok(authorized) =
    endpoint
    |> client.with_headers(fn() { [#("authorization", "Bearer good")] })
    |> client.http
    |> client.connect
  let assert Ok(client.Succeeded("hi Ada", _)) =
    client.call(authorized, echo_definition(), "Ada")
  client.close(authorized)

  // Headers are computed for each request: the first token is bad, the
  // second good.
  // The token source owns its mailbox. Header workers request values instead
  // of receiving from the test process's Subject.
  let ready = process.new_subject()
  let _ =
    process.spawn(fn() {
      let tokens = process.new_subject()
      process.send(ready, tokens)
      let first = process.receive_forever(tokens)
      process.send(first, "bad")
      let second = process.receive_forever(tokens)
      process.send(second, "good")
    })
  let assert Ok(tokens) = process.receive(ready, 1000)
  let assert Ok(refreshing) =
    endpoint
    |> client.with_headers(fn() {
      let token = process.call(tokens, 1000, fn(reply) { reply })
      [#("authorization", "Bearer " <> token)]
    })
    |> client.http
    |> client.connect
  let assert Error(client.HttpStatus(401, Some(rejected))) =
    client.discover(refreshing) |> reason_support.of
  let assert True = string.contains(rejected, "invalid_token")
  let assert Ok(_) = client.discover(refreshing)
  client.close(refreshing)
  http.stop(handler)
}

pub fn json_rpc_errors_arrive_as_rpc_error_test() {
  let needs_elicitation =
    tool.define("needs_elicitation", named_input(), codec.string())
    |> tool.with_required_client_capabilities(["elicitation"])
    |> tool.handle(Ok)
  let peer = testing.connect(server.new([needs_elicitation]), Nil)

  // An unknown tool is invalid params.
  let assert Error(client.RpcError(-32_602, _, _)) =
    client.call(peer, echo_definition(), "nobody") |> reason_support.of

  // A missing client capability names the capability in `data`.
  let assert Error(client.RpcError(-32_021, _, Some(data))) =
    client.call(
      peer,
      tool.define("needs_elicitation", named_input(), codec.string()),
      "x",
    )
    |> reason_support.of
  let assert value.Object([
    #(
      "requiredCapabilities",
      value.Object([#("elicitation", value.Object([]))]),
    ),
  ]) = data
  client.close(peer)
}

// --- deadlines, cancellation and correlation ---------------------------------

pub fn http_deadline_ends_the_call_and_cancels_the_handler_test() {
  let observed = process.new_subject()
  let #(handler, url) = start_http(local_server(observed))
  let peer = connect_url(url)
  let started = monotonic_ms()
  let assert Error(client.DeadlinePassed(client.MaybeSent)) =
    peer
    |> client.with_deadline(deadline.after(duration.milliseconds(300)))
    |> client.call(slow_definition(), "late")
    |> reason_support.of
  let elapsed = monotonic_ms() - started
  let assert True = elapsed >= 250 && elapsed < 1500
  // MCP cancels by closing the connection: the handler sees it.
  let assert Ok("cancelled") = process.receive(observed, 2000)
  // The next call on the same client reconnects.
  let assert Ok(client.Succeeded("hello again", _)) =
    client.call(peer, echo_definition(), "again")
  client.close(peer)
  http.stop(handler)
}

pub fn http_cancellation_ends_the_call_and_cancels_the_handler_test() {
  let observed = process.new_subject()
  let #(handler, url) = start_http(local_server(observed))
  let peer = connect_url(url)
  let outcome = {
    use token <- cancellation.with_token
    let _ =
      process.spawn(fn() {
        process.sleep(500)
        cancellation.cancel(token)
      })
    peer
    |> client.with_cancellation(token)
    |> client.call(slow_definition(), "cancel me")
  }
  let assert Error(client.Cancelled(_)) = outcome |> reason_support.of
  let assert Ok("cancelled") = process.receive(observed, 2000)
  let assert Ok(client.Succeeded("hello after", _)) =
    client.call(peer, echo_definition(), "after")
  client.close(peer)
  http.stop(handler)
}

/// Closing a client cancels its in-flight HTTP calls at once: each call's
/// connection closes, which cancels it on the server, and `close` does not
/// wait for the response to drain.
pub fn http_close_cancels_in_flight_calls_without_draining_test() {
  let observed = process.new_subject()
  let #(handler, url) = start_http(local_server(observed))
  let peer = connect_url(url)
  let done = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(done, client.call(peer, slow_definition(), "in flight"))
    })
  // Let the request reach the handler.
  process.sleep(300)
  let closing = monotonic_ms()
  client.close(peer)
  let closed_in = monotonic_ms() - closing
  let outcome = process.receive(done, 2000)
  let cancelled = process.receive(observed, 2000)
  http.stop(handler)
  let assert True = closed_in < 1000
  let assert Ok(Error(error)) = outcome
  let assert client.ClientClosed(client.MaybeSent) = client.reason(error)
  let assert Ok("cancelled") = cancelled
}

pub fn in_process_close_cancels_in_flight_calls_at_once_test() {
  let observed = process.new_subject()
  let peer = testing.connect(local_server(observed), Nil)
  let done = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(done, client.call(peer, slow_definition(), "in flight"))
    })
  process.sleep(200)
  let closing = monotonic_ms()
  client.close(peer)
  let closed_in = monotonic_ms() - closing
  let assert True = closed_in < 500
  let assert Ok(Error(error)) = process.receive(done, 1000)
  let assert client.ClientClosed(client.MaybeSent) = client.reason(error)
  let assert Ok("cancelled") = process.receive(observed, 2000)
}

pub fn in_process_call_after_close_is_a_closed_client_test() {
  let peer = testing.connect(local_server(process.new_subject()), Nil)
  client.close(peer)
  let assert Error(client.ClientClosed(client.NotSent)) =
    client.call(peer, echo_definition(), "Ada") |> reason_support.of
  let assert Error(client.ClientClosed(client.NotSent)) =
    client.listen(peer, [subscriptions.ToolsListChanged]) |> reason_support.of
}

// The runtime's own limit is 30 s; a longer client timeout must win. gleeunit
// stops a plain test after 5 s; this generator form allows 60 s.
pub fn in_process_call_may_outlast_the_default_runtime_limit_test_() {
  #(atom.create("timeout"), 60, fn() {
    let long =
      tool.define("long", named_input(), codec.string())
      |> tool.handle(fn(name) {
        process.sleep(31_000)
        Ok("done " <> name)
      })
    let assert Ok(peer) =
      client.in_process(server.new([long]), Nil)
      |> client.with_timeout(duration.seconds(45))
      |> client.connect
    let assert Ok(client.Succeeded("done Ada", _)) =
      client.call(
        peer,
        tool.define("long", named_input(), codec.string()),
        "Ada",
      )
    client.close(peer)
  })
}

pub fn in_process_deadline_and_cancellation_cancel_the_handler_test() {
  let observed = process.new_subject()
  let peer = testing.connect(local_server(observed), Nil)
  let assert Error(client.DeadlinePassed(client.MaybeSent)) =
    peer
    |> client.with_deadline(deadline.after(duration.milliseconds(200)))
    |> client.call(slow_definition(), "late")
    |> reason_support.of
  let assert Ok("cancelled") = process.receive(observed, 2000)
  let outcome = {
    use token <- cancellation.with_token
    let _ =
      process.spawn(fn() {
        process.sleep(150)
        cancellation.cancel(token)
      })
    peer
    |> client.with_cancellation(token)
    |> client.call(slow_definition(), "cancel me")
  }
  let assert Error(client.Cancelled(_)) = outcome |> reason_support.of
  let assert Ok("cancelled") = process.receive(observed, 2000)
  client.close(peer)
}

pub fn in_process_work_that_already_ended_starts_no_handler_test() {
  let started = process.new_subject()
  let recording =
    echo_definition()
    |> tool.handle(fn(name) {
      process.send(started, name)
      Ok(name)
    })
  let peer = testing.connect(server.new([recording]), Nil)
  let expired =
    client.with_deadline(peer, deadline.after(duration.milliseconds(0)))
  let assert Error(client.DeadlinePassed(client.NotSent)) =
    client.call(expired, echo_definition(), "expired") |> reason_support.of
  use token <- cancellation.with_token
  cancellation.cancel(token)
  let cancelled = client.with_cancellation(peer, token)
  let assert Error(client.Cancelled(client.NotSent)) =
    client.call(cancelled, echo_definition(), "cancelled") |> reason_support.of
  let assert Error(client.Cancelled(client.NotSent)) =
    client.listen(cancelled, [subscriptions.ToolsListChanged])
    |> reason_support.of
  let assert Error(Nil) = process.receive(started, 200)
  client.close(peer)
}

// Nothing listens on this port, so a request that was tried would fail to
// connect instead.
pub fn http_work_that_already_ended_is_not_sent_test() {
  let assert Ok(endpoint) = client.endpoint("http://127.0.0.1:1/mcp")
  let assert Ok(peer) = client.connect(client.http(endpoint))
  let wanted = [subscriptions.ToolsListChanged]
  let expired =
    client.with_deadline(peer, deadline.after(duration.milliseconds(0)))
  let assert Error(client.DeadlinePassed(client.NotSent)) =
    client.call(expired, echo_definition(), "expired") |> reason_support.of
  let assert Error(client.DeadlinePassed(client.NotSent)) =
    client.listen(expired, wanted) |> reason_support.of
  use token <- cancellation.with_token
  cancellation.cancel(token)
  let cancelled = client.with_cancellation(peer, token)
  let assert Error(client.Cancelled(client.NotSent)) =
    client.call(cancelled, echo_definition(), "cancelled") |> reason_support.of
  let assert Error(client.Cancelled(client.NotSent)) =
    client.listen(cancelled, wanted) |> reason_support.of
  client.close(peer)
}

pub fn in_process_overload_is_too_many_pending_calls_test() {
  let peer = testing.connect(server.new([]), Nil)
  let listen = fn() { client.listen(peer, [subscriptions.ToolsListChanged]) }
  let opened = list.repeat(Nil, 100) |> list.map(fn(_) { listen() })
  assert list.all(opened, result.is_ok)
  let assert Error(error) = listen()
  let assert client.TooManyPendingCalls(100) = client.reason(error)
  assert client.kind(error) == client.Overloaded
  client.close(peer)
}

// The access policy runs in the server. While it holds the server, the client
// still ends a read and a call on time. The order of events shows it, not a
// clock: the policy holds until the gate opens, which happens only after both
// ended. A client that waits for the server gets on only once the policy gave
// up, soon enough for the 5 s that gleeunit allows.
pub fn in_process_slow_access_policy_holds_nobody_else_test() {
  let gate = process.spawn(process.sleep_forever)
  let entered = process.new_subject()
  let gave_up = process.new_subject()
  let slow =
    server.new([echo_definition() |> tool.handle(Ok)])
    |> server.with_tool_access(
      visible: fn(_, _) {
        process.send(entered, Nil)
        case exits_within(gate, 4000) {
          True -> Nil
          False -> process.send(gave_up, Nil)
        }
        True
      },
      callable: fn(_, _) { True },
    )
  let peer = testing.connect(slow, Nil)
  let assert Ok(stream) = client.listen(peer, [subscriptions.ToolsListChanged])
  let slow_call = process.new_subject()
  let _ =
    process.spawn(fn() {
      client.call(peer, echo_definition(), "Ada")
      |> result.is_ok
      |> process.send(slow_call, _)
    })
  let assert Ok(Nil) = process.receive(entered, 4000)
  let assert Ok(None) =
    client.next_notification(stream, duration.milliseconds(100))
  let short = client.with_deadline(peer, deadline.after(duration.seconds(1)))
  let assert Error(client.DeadlinePassed(client.MaybeSent)) =
    client.call(short, echo_definition(), "late") |> reason_support.of
  assert process.receive(gave_up, 0) == Error(Nil)
  process.unlink(gate)
  process.kill(gate)
  let assert Ok(True) = process.receive(slow_call, 5000)
  client.close(peer)
}

fn exits_within(pid: process.Pid, milliseconds: Int) -> Bool {
  let monitor = process.monitor(pid)
  let exited =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(milliseconds)
  process.demonitor_process(monitor)
  result.is_ok(exited)
}

// A view may allow more time than the client's timeout; the shorter one wins
// and the handler is told.
pub fn in_process_timeout_ends_a_call_whose_view_allows_more_test() {
  let observed = process.new_subject()
  let assert Ok(peer) =
    client.in_process(local_server(observed), Nil)
    |> client.with_timeout(duration.milliseconds(300))
    |> client.connect
  let started = monotonic_ms()
  let assert Error(client.TimedOut(client.MaybeSent)) =
    peer
    |> client.with_deadline(deadline.after(duration.seconds(10)))
    |> client.call(slow_definition(), "late")
    |> reason_support.of
  let assert True = monotonic_ms() - started < 1500
  let assert Ok("cancelled") = process.receive(observed, 1000)
  client.close(peer)
}

pub fn in_process_call_is_cancelled_when_its_caller_exits_test() {
  let observed = process.new_subject()
  let peer = testing.connect(local_server(observed), Nil)
  let caller =
    process.spawn_unlinked(fn() {
      client.call(peer, slow_definition(), "abandoned")
    })
  process.sleep(200)
  process.kill(caller)
  let assert Ok("cancelled") = process.receive(observed, 1500)
  client.close(peer)
}

// 100 streams may be open at once; a listener that exits frees its place.
pub fn in_process_listeners_that_exit_free_their_places_test() {
  let peer = testing.connect(server.new([]), Nil)
  let opened = process.new_subject()
  list.repeat(Nil, 100)
  |> list.each(fn(_) {
    process.spawn_unlinked(fn() {
      let outcome = client.listen(peer, [subscriptions.ToolsListChanged])
      process.send(opened, result.is_ok(outcome))
    })
  })
  list.repeat(Nil, 100)
  |> list.each(fn(_) {
    let assert Ok(True) = process.receive(opened, 2000)
  })
  process.sleep(200)
  let assert Ok(_) = client.listen(peer, [subscriptions.ToolsListChanged])
  client.close(peer)
}

pub fn in_process_listen_ends_when_its_view_is_cancelled_test() {
  let peer = testing.connect(server.new([]), Nil)
  use token <- cancellation.with_token
  let assert Ok(subscription) =
    client.with_cancellation(peer, token)
    |> client.listen([subscriptions.ToolsListChanged])
  let _ =
    process.spawn(fn() {
      process.sleep(200)
      cancellation.cancel(token)
    })
  let started = monotonic_ms()
  let assert Error(client.Cancelled(client.MaybeSent)) =
    client.next_notification(subscription, duration.seconds(3))
    |> reason_support.of
  let assert True = monotonic_ms() - started < 1500
  client.close(peer)
}

pub fn in_process_calls_leave_nothing_in_the_callers_mailbox_test() {
  let observed = process.new_subject()
  let peer = testing.connect(local_server(observed), Nil)
  let before = mailbox_size(process.self())
  list.repeat(Nil, 100)
  |> list.each(fn(_) {
    let assert Ok(_) = client.call(peer, echo_definition(), "Ada")
  })
  let assert Error(client.DeadlinePassed(client.MaybeSent)) =
    client.with_deadline(peer, deadline.after(duration.milliseconds(100)))
    |> client.call(slow_definition(), "late")
    |> reason_support.of
  let assert Ok("cancelled") = process.receive(observed, 1000)
  process.sleep(100)
  assert mailbox_size(process.self()) == before
  client.close(peer)
}

pub fn in_process_closed_stream_reports_its_end_test() {
  let peer = testing.connect(server.new([]), Nil)
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  client.close_subscription(subscription)
  let assert Error(client.ConnectionClosed(client.Completed)) =
    client.next_notification(subscription, duration.milliseconds(200))
    |> reason_support.of
  client.close(peer)
}

pub fn in_process_listen_ends_at_its_view_deadline_test() {
  let peer = testing.connect(server.new([]), Nil)
  let assert Ok(subscription) =
    client.with_deadline(peer, deadline.after(duration.milliseconds(300)))
    |> client.listen([subscriptions.ToolsListChanged])
  let started = monotonic_ms()
  let assert Error(client.DeadlinePassed(client.MaybeSent)) =
    client.next_notification(subscription, duration.seconds(3))
    |> reason_support.of
  let assert True = monotonic_ms() - started < 1500
  client.close(peer)
}

pub fn stdio_cancellation_reaches_the_child_test() {
  let peer = connect_runner()
  let outcome = {
    use token <- cancellation.with_token
    let _ =
      process.spawn(fn() {
        process.sleep(300)
        cancellation.cancel(token)
      })
    peer
    |> client.with_cancellation(token)
    |> client.call(runner_property_definition("wait", "ms"), 3000)
  }
  let assert Error(client.Cancelled(_)) = outcome |> reason_support.of
  // The child received notifications/cancelled: its handler saw the
  // cancellation and recorded it.
  let was_cancelled =
    tool.define("was_cancelled", test_codec.no_input(), codec.bool())
  let assert Ok(client.Succeeded(True, _)) =
    wait_until_cancelled(peer, was_cancelled, 20)
  client.close(peer)
}

fn wait_until_cancelled(
  peer: client.Client,
  definition: tool.Definition(Nil, Bool),
  attempts: Int,
) -> Result(client.ToolResult(Bool), client.Error) {
  case client.call(peer, definition, Nil) {
    Ok(client.Succeeded(False, _)) if attempts > 0 -> {
      process.sleep(50)
      wait_until_cancelled(peer, definition, attempts - 1)
    }
    other -> other
  }
}

pub fn correlation_reaches_the_handler_and_client_telemetry_test() {
  let whoami =
    tool.define("whoami", test_codec.no_input(), codec.string())
    |> tool.handle_call(fn(call, _) {
      Ok(tool.complete(correlation.to_string(tool.correlation(call))))
    })
  let ask =
    tool.define("ask", test_codec.no_input(), codec.string())
    |> tool.handle_call(fn(_call, _) {
      Ok(
        tool.request_input(
          dict.from_list([
            #(
              "confirm",
              tool.InputRequest(
                tool.Elicitation,
                value.Object([#("message", value.String("ok?"))]),
              ),
            ),
          ]),
        ),
      )
    })
  let service =
    server.new([
      whoami,
      ask,
      fail_definition()
        |> tool.handle(fn(_) { Error(Nil) }),
    ])
  let assert Ok(peer) =
    client.in_process(service, Nil)
    |> client.with_label("correlated-client")
    |> client.with_input_methods([tool.Elicitation])
    |> client.connect
  let tag = correlation.from_key("client-test-correlation")
  let tagged = client.with_correlation(peer, tag)

  let events = process.new_subject()
  let attachment =
    sinal.observe(telemetry.client_call_event(), fn(_measurements, meta) {
      case meta.client {
        Some("correlated-client") -> process.send(events, meta)
        _ -> Nil
      }
    })

  let whoami_definition =
    tool.define("whoami", test_codec.no_input(), codec.string())
  let assert Ok(client.Succeeded(seen, _)) =
    client.call(tagged, whoami_definition, Nil)
  let assert True = seen == correlation.to_string(tag)
  // A client without a correlation sends none; the server mints one.
  let assert Ok(client.Succeeded(minted, _)) =
    client.call(peer, whoami_definition, Nil)
  let assert True = minted != correlation.to_string(tag)
  let assert 32 = string.length(minted)
  let assert Ok(client.ToolFailed(_, _)) =
    client.call(tagged, fail_definition(), "x")
  let assert Ok(client.InputRequired(_, _)) =
    client.call(
      tagged,
      tool.define("ask", test_codec.no_input(), codec.string()),
      Nil,
    )
  let assert Error(client.RpcError(..)) =
    client.call(tagged, echo_definition(), "x") |> reason_support.of
  let assert Ok(_) = client.discover(tagged)
  let _ = sinal.detach(attachment)

  let metas = drain(events, [])
  let assert [first, untagged, failed, input, rpc, discovered] = metas
  let assert telemetry.ClientCallMeta(
    "tools/call",
    Some("whoami"),
    telemetry.CallCompleted,
    _,
    Some("correlated-client"),
  ) = first
  // The untagged view minted the correlation the server saw.
  let assert telemetry.ClientCallMeta(
    "tools/call",
    Some("whoami"),
    telemetry.CallCompleted,
    untagged_correlation,
    _,
  ) = untagged
  let assert True = correlation.to_string(untagged_correlation) == minted
  let assert telemetry.ClientCallMeta(
    "tools/call",
    Some("fail"),
    telemetry.CallToolFailed,
    _,
    _,
  ) = failed
  let assert telemetry.ClientCallMeta(
    "tools/call",
    Some("ask"),
    telemetry.CallInputRequired,
    _,
    _,
  ) = input
  let assert telemetry.ClientCallMeta(
    "tools/call",
    Some("echo"),
    telemetry.CallFailed,
    _,
    _,
  ) = rpc
  let assert telemetry.ClientCallMeta(
    "server/discover",
    None,
    telemetry.CallCompleted,
    found,
    _,
  ) = discovered
  let assert True = correlation.to_string(found) == correlation.to_string(tag)
  client.close(peer)
}

fn drain(subject: Subject(a), acc: List(a)) -> List(a) {
  case process.receive(subject, 100) {
    Ok(item) -> drain(subject, [item, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}

// --- calls -------------------------------------------------------------------

pub fn http_client_discovery_and_typed_calls_test() {
  let observed = process.new_subject()
  let #(handler, url) = start_http(local_server(observed))
  let peer = connect_url(url)

  let assert Ok(discovery) = client.discover(peer)
  let assert True = list.contains(discovery.supported_versions, "2026-07-28")

  let assert Ok([
    content.TextResourceContents(
      "memory://client-note",
      "client resource",
      Some("text/plain"),
      [],
    ),
  ]) = client.read_resource(peer, "memory://client-note")
  let assert Ok(prompts.PromptResult(
    Some("client prompt"),
    [
      prompts.PromptMessage(
        content.UserRole,
        content.TextContent("greeting", None, []),
      ),
    ],
    [],
  )) = client.get_prompt(peer, "client-prompt", dict.new())
  let assert Ok(completion.Values(["gleam-next"], Some(1), Some(False))) =
    client.complete(
      peer,
      completion.Request(
        completion.PromptReference("client-prompt"),
        "topic",
        "gleam",
        dict.new(),
      ),
    )

  let assert Ok(echoed) = client.call(peer, echo_definition(), "MCP")
  let assert client.Succeeded(
    "hello MCP",
    [content.TextContent("hello MCP", None, [])],
  ) = echoed

  let assert Ok(client.ToolFailed(
    [content.TextContent(error_json, None, [])],
    None,
  )) = client.call(peer, fail_definition(), "MCP")
  let assert Ok(#("not_found", "The requested record is unavailable.")) =
    codec.decode_json(fail_error_codec(), error_json)

  let assert Ok(client.ToolFailed(
    [content.TextContent("Tool execution failed.", None, [])],
    None,
  )) = client.call(peer, default_error_definition(), "MCP")

  let assert Ok(client.Succeeded(
    [content.TextContent("content-only reply", None, [])],
    [content.TextContent("content-only reply", None, [])],
  )) = client.call(peer, say_definition(), "MCP")

  let assert Ok(client.Succeeded(blocks, content_blocks)) =
    client.call(peer, rich_definition(), "MCP")
  let assert True = blocks == rich_blocks()
  let assert True = content_blocks == rich_blocks()

  // Big numbers keep every digit, typed and discovered.
  let exact_token =
    "1234567890123456789012345678901234567890.1234567890123456789"
  let assert Ok(exact) =
    number.parse(exact_token, number.limits(1024, 100, 1000))
  let assert Ok(client.Succeeded(typed, _)) =
    client.call(peer, exact_definition(), exact)
  let assert True = typed == exact
  let assert Ok(declarations) = client.list_tools(peer)
  let assert [exact_declaration] =
    list.filter(declarations, fn(declaration) { declaration.name == "exact" })
  let assert Ok(client.Succeeded(Some(value.Number(discovered)), _)) =
    client.call_discovered(
      peer,
      exact_declaration,
      value.Object([#("value", value.Number(exact))]),
    )
  let assert True = discovered == exact

  // A short client timeout ends a slow call.
  let assert Ok(endpoint) = client.endpoint(url)
  let config = client.http(endpoint)
  let assert Ok(timeout_peer) =
    config
    |> client.with_timeout(duration.milliseconds(300))
    |> client.connect
  let assert Error(client.TimedOut(_)) =
    client.call(timeout_peer, slow_definition(), "MCP") |> reason_support.of
  let assert Ok("cancelled") = process.receive(observed, 2000)
  client.close(timeout_peer)

  // A response beyond the client's byte limit.
  let assert Ok(bounded) =
    config
    |> client.with_max_response_bytes(8)
    |> client.connect
  let assert Error(client.ResponseTooLarge(8)) =
    client.discover(bounded) |> reason_support.of
  client.close(bounded)

  client.close(peer)
  http.stop(handler)
}

pub fn raw_calls_and_listings_test() {
  let observed = process.new_subject()
  let #(handler, url) = start_http(local_server(observed))
  let peer = connect_url(url)

  let assert Ok(value.Object(discovery)) =
    client.call_raw(peer, "server/discover", None, [])
  let assert Ok(_) = list.key_find(discovery, "supportedVersions")

  let assert Ok(value.Object(page)) =
    client.call_raw(peer, "tools/list", None, [])
  let assert Ok(value.String(cursor)) = list.key_find(page, "nextCursor")
  // A cursor from another listing family, and a forged one, are refused.
  let assert Error(client.RpcError(..)) =
    client.call_raw(peer, "prompts/list", None, [
      #("cursor", json.string(cursor)),
    ])
    |> reason_support.of
  let assert Error(client.RpcError(..)) =
    client.call_raw(peer, "tools/list", None, [
      #("cursor", json.string("invalid-cursor")),
    ])
    |> reason_support.of

  // The default error text, through the raw call.
  let assert Ok(value.Object(failed)) =
    client.call_raw(peer, "tools/call", Some("default_error"), [
      #("name", json.string("default_error")),
      #("arguments", json.object([#("name", json.string("MCP"))])),
    ])
  let assert Ok(value.Bool(True)) = list.key_find(failed, "isError")
  let assert Error(client.InvalidArguments(_)) =
    client.call_raw(peer, "tools/call", None, []) |> reason_support.of
  let assert Error(client.InvalidArguments(_)) =
    client.call_raw(peer, "tools/list", Some("echo"), []) |> reason_support.of

  let assert Ok(tools) = client.list_tools(peer)
  let assert 108 = list.length(tools)
  let assert True =
    list.any(tools, fn(declaration) { declaration.name == "list-1" })
  let assert Ok(raw_tools) = client.list_raw(peer, "tools/list", "tools")
  let assert 108 = list.length(raw_tools)
  let assert Ok(resource_list) = client.list_resources(peer)
  let assert True =
    list.any(resource_list, fn(resource) {
      resource.uri == "memory://client-note"
    })
  let assert Ok(template_list) = client.list_resource_templates(peer)
  let assert True =
    list.any(template_list, fn(template) {
      template.uri_template == "memory://client/{name}"
    })
  let assert Ok(prompt_list) = client.list_prompts(peer)
  let assert True =
    list.any(prompt_list, fn(prompt) { prompt.name == "client-prompt" })

  // The input schema is an exact Value that loads as a contract.
  let assert [echo_declaration] =
    list.filter(tools, fn(declaration) { declaration.name == "echo" })
  let assert value.Object(_) = echo_declaration.input_schema
  let assert Ok(_) = tool.input_contract(echo_declaration)
  let assert value.Object(schema) = echo_declaration.input_schema
  let assert Ok(value.String("object")) = list.key_find(schema, "type")
  let assert Ok(value.Object(properties)) = list.key_find(schema, "properties")
  let assert Ok(_) = list.key_find(properties, "name")

  client.close(peer)
  http.stop(handler)
}

pub fn admitted_definition_uses_plain_mcp_errors_and_typed_client_call_test() {
  let input = named_input()
  let success = tool.define("definition_success", input, codec.string())
  let default = tool.define("definition_default_error", input, codec.string())
  let rendered = tool.define("definition_rendered_error", input, codec.string())
  let service =
    server.new([
      tool.handle(success, fn(name) { Ok("hello " <> name) }),
      tool.handle(default, fn(_name) { Error("private secret") }),
      tool.handle_with_error_renderer(
        rendered,
        fn(_name) { Error("record missing") },
        fn(error) { tool.error_message("Public: " <> error) },
      ),
    ])
  let #(handler, url) = start_http(service)
  let peer = connect_url(url)
  let assert Ok(client.Succeeded("hello world", [first])) =
    client.call(peer, success, "world")
  let assert True = first == content.text("hello world")
  let assert Ok(client.ToolFailed([default_block], None)) =
    client.call(peer, default, "world")
  let assert True = default_block == content.text("Tool execution failed.")
  let assert Ok(client.ToolFailed([rendered_block], None)) =
    client.call(peer, rendered, "world")
  let assert True = rendered_block == content.text("Public: record missing")
  client.close(peer)
  http.stop(handler)
}

pub fn call_discovered_and_listing_bounds_are_explicit_test() {
  let observed = process.new_subject()
  let #(handler, url) = start_http(local_server(observed))
  let assert Ok(endpoint) = client.endpoint(url)
  let base = client.http(endpoint)
  let assert Ok(peer) = client.connect(base)
  let assert Ok(declarations) = client.list_tools(peer)
  let assert [echo_declaration] =
    list.filter(declarations, fn(declaration) { declaration.name == "echo" })
  let assert Ok(client.Succeeded(Some(value.String("hello remote")), [block])) =
    client.call_discovered(
      peer,
      echo_declaration,
      value.Object([#("name", value.String("remote"))]),
    )
  let assert True = block == content.text("hello remote")
  // A content-only result has no structured output.
  let assert [say_declaration] =
    list.filter(declarations, fn(declaration) { declaration.name == "say" })
  let assert Ok(client.Succeeded(None, _)) =
    client.call_discovered(
      peer,
      say_declaration,
      value.Object([#("name", value.String("remote"))]),
    )
  let assert Error(client.InvalidArguments(_)) =
    client.call_discovered(
      peer,
      echo_declaration,
      value.String("not arguments"),
    )
    |> reason_support.of
  let assert Error(client.InvalidArguments(_)) =
    client.call_discovered(peer, echo_declaration, value.Array([]))
    |> reason_support.of

  let assert Ok(item_limited) =
    base |> client.with_listing_limits(256, 3) |> client.connect
  let assert Error(client.ListingLimitExceeded(3)) =
    client.list_tools(item_limited) |> reason_support.of
  let assert Error(client.ListingLimitExceeded(3)) =
    client.list_raw(item_limited, "tools/list", "tools") |> reason_support.of
  client.close(item_limited)
  let assert Ok(page_limited) =
    base |> client.with_listing_limits(1, 10_000) |> client.connect
  let assert Error(client.ListingLimitExceeded(1)) =
    client.list_tools(page_limited) |> reason_support.of
  client.close(page_limited)

  client.close(peer)
  let assert Error(closed) =
    client.call_discovered(
      peer,
      echo_declaration,
      value.Object([#("name", value.String("closed"))]),
    )
  let assert client.Unreachable = client.kind(closed)
  http.stop(handler)
}

pub fn repeated_listing_cursor_is_malformed_test() {
  let assert Ok(peer) =
    client.connect(answering_peer("{\"tools\":[],\"nextCursor\":\"same\"}"))
  let assert Error(client.MalformedResponse(_)) =
    client.list_tools(peer) |> reason_support.of
  let assert Error(client.MalformedResponse(_)) =
    client.list_raw(peer, "tools/list", "tools") |> reason_support.of
  client.close(peer)
}

fn trusting(
  endpoint: client.Endpoint,
  ca_cert_file: String,
) -> client.Endpoint {
  client.with_http_client(
    endpoint,
    client.Own(
      connect_timeout: duration.seconds(10),
      ca_cert_file: Some(ca_cert_file),
    ),
  )
}

pub fn invalid_configuration_fails_before_transport_start_test() {
  let assert Ok(endpoint) = client.endpoint("http://127.0.0.1/")
  let http_config = client.http(endpoint)
  let assert Error(client.InvalidConfig(client.ListingLimits)) =
    http_config
    |> client.with_listing_limits(0, 1)
    |> client.connect
    |> reason_support.of
  let assert Error(client.InvalidConfig(client.ListingLimits)) =
    client.command("/bin/echo", [])
    |> client.stdio
    |> client.with_listing_limits(1, 0)
    |> client.connect
    |> reason_support.of
  let assert Error(client.InvalidConfig(client.RequestTimeout)) =
    http_config
    |> client.with_timeout(duration.milliseconds(0))
    |> client.connect
    |> reason_support.of
  let assert Error(client.InvalidConfig(client.ConnectTimeout)) =
    endpoint
    |> client.with_http_client(client.Own(duration.milliseconds(0), None))
    |> client.http
    |> client.connect
    |> reason_support.of
  let assert Error(client.InvalidConfig(client.ConnectTimeout)) =
    client.command("/bin/echo", [])
    |> client.with_connect_timeout(duration.milliseconds(0))
    |> client.stdio
    |> client.connect
    |> reason_support.of
  let assert Error(client.InvalidConfig(client.MaxResponseBytes)) =
    http_config
    |> client.with_max_response_bytes(0)
    |> client.connect
    |> reason_support.of
  let assert Error(client.InvalidConfig(client.MaxPendingCalls)) =
    client.command("/bin/echo", [])
    |> client.with_max_pending_calls(0)
    |> client.stdio
    |> client.connect
    |> reason_support.of
  let assert Error(client.InvalidConfig(client.CaCertFile)) =
    endpoint
    |> trusting("test/fixtures/tls/root-ca.crt")
    |> client.http
    |> client.connect
    |> reason_support.of
  let assert Error(client.InvalidConfig(client.Url)) =
    client.endpoint("ftp://x/") |> reason_support.of
  let assert Error(client.InvalidConfig(client.Url)) =
    client.endpoint("http://127.0.0.1/?query") |> reason_support.of
  let assert Error(client.InvalidConfig(client.Url)) =
    client.endpoint("http://user@127.0.0.1/") |> reason_support.of
}

pub fn configured_large_structured_response_uses_client_parser_bound_test() {
  let large_output = string.repeat("x", 10_486_000)
  let definition =
    tool.define("large-structured", named_input(), codec.string())
  let assert Ok(handler) =
    http.start(
      http.new(
        server.new([tool.handle(definition, fn(_name) { Ok(large_output) })]),
      )
      |> http.with_max_response_bytes(30_000_000),
    )
  let assert Ok(endpoint) = client.endpoint(url_of(handler))
  let config = client.http(endpoint)
  let assert Ok(peer) =
    config
    |> client.with_max_response_bytes(30_000_000)
    |> client.connect
  let assert Ok(client.Succeeded(actual, _)) =
    client.call(peer, definition, "large")
  let assert 10_486_000 = string.byte_size(actual)
  client.close(peer)
  http.stop(handler)
}

/// Nothing is sent, so the failure must not blame the response.
pub fn request_over_the_http_limits_is_not_sent_test() {
  let definition = tool.define("size", named_input(), codec.int())
  let assert Ok(listener) =
    server.new([
      tool.handle(definition, fn(name) { Ok(string.byte_size(name)) }),
    ])
    |> http.new
    |> http.with_max_body_bytes(4_000_000)
    |> http.start
  let assert Ok(endpoint) = client.endpoint(url_of(listener))
  let large = string.repeat("x", 1_048_576)

  let assert Ok(peer) = client.connect(client.http(endpoint))
  let assert Error(refused) = client.call(peer, definition, large)
  let assert client.InvalidArguments(detail) = client.reason(refused)
  assert string.contains(detail, "1048576") as detail
  assert client.evidence(refused) == client.NotSent
  client.close(peer)

  // The caller's own HTTP Gun client raises the limit.
  let assert Ok(gun) =
    gun_config.default()
    |> gun_config.with_destination(
      destination.default() |> destination.allow_loopback,
    )
    |> gun_config.with_max_request_body_bytes(4_000_000)
    |> http_gun.start
  let assert Ok(peer) =
    endpoint
    |> client.with_http_client(client.Lent(gun))
    |> client.http
    |> client.connect
  let assert Ok(client.Succeeded(1_048_576, _)) =
    client.call(peer, definition, large)
  client.close(peer)
  http_gun.stop(gun)
  http.stop(listener)
}

// Each notification is far below the limit; together they pass it before the
// answer arrives.
pub fn the_response_limit_counts_a_whole_streamed_answer_test() {
  let discover = fn(limit_gun, limit_relay) {
    let notification = <<
      "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\"}\n\n",
    >>
    let answer =
      response.new(200)
      |> response.set_header("content-type", "text/event-stream")
      |> response.set_body(list.repeat(notification, 5))
    let assert Ok(gun) =
      [
        gun_testing.exchange(
          request.new() |> request.set_body(<<>>),
          gun_testing.Respond(answer, gun_testing.Finished([])),
        ),
      ]
      |> gun_testing.script
      |> gun_testing.matching(fn(_, _) { True })
      |> gun_testing.playback(gun_config.default())
    let assert Ok(endpoint) = client.endpoint("http://127.0.0.1/")
    let assert Ok(peer) =
      endpoint
      |> client.with_http_client(client.Lent(limit_gun(gun)))
      |> client.http
      |> limit_relay
      |> client.connect
    let failure = client.discover(peer) |> reason_support.of
    client.close(peer)
    http_gun.stop(gun)
    failure
  }

  let assert Error(client.ResponseTooLarge(200)) =
    discover(fn(gun) { gun }, client.with_max_response_bytes(_, 200))
  // The smaller limit of the caller's own client applies, and is the one named.
  let assert Error(client.ResponseTooLarge(150)) =
    discover(http_gun.with_body_limit(_, 150), client.with_max_response_bytes(
      _,
      200,
    ))
  // Within the limit, the stream is read to its end, which brings no answer.
  let assert Error(client.ConnectionClosed(client.MaybeSent)) =
    discover(fn(gun) { gun }, fn(config) { config })
}

pub fn a_body_limit_of_the_callers_client_ends_a_listen_stream_test() {
  let #(handler, url) = start_http(server.new([]))
  let assert Ok(gun) =
    gun_config.default()
    |> gun_config.with_destination(
      destination.default() |> destination.allow_loopback,
    )
    |> http_gun.start
  let assert Ok(endpoint) = client.endpoint(url)
  let lent = fn(gun) {
    endpoint |> client.with_http_client(client.Lent(gun)) |> client.http
  }
  let listen = fn(config) {
    let assert Ok(peer) = client.connect(config)
    let assert Ok(subscription) =
      client.listen(peer, [subscriptions.ToolsListChanged])
    #(peer, subscription)
  }
  let #(limited, ending) = listen(lent(http_gun.with_body_limit(gun, 600)))
  // Relay's own limit is for each event, so these streams pass 600 bytes.
  let #(open, lasting) =
    lent(gun) |> client.with_max_response_bytes(600) |> listen
  let #(owned, also_lasting) =
    client.http(endpoint) |> client.with_max_response_bytes(600) |> listen

  churn(handler, 10)

  let assert Error(ended) = await_end(ending, 3)
  assert client.reason(ended) == client.ResponseTooLarge(600)
  let assert Ok(Nil) = await_end(lasting, 1)
  let assert Ok(Nil) = await_end(also_lasting, 1)
  client.close(limited)
  client.close(open)
  client.close(owned)
  http_gun.stop(gun)
  http.stop(handler)
}

// The first event acknowledges the subscription. It arrives in one piece.
pub fn a_listen_event_over_the_limit_ends_the_stream_test() {
  let #(handler, url) = start_http(server.new([]))
  let assert Ok(endpoint) = client.endpoint(url)
  let config = client.http(endpoint)
  let assert Ok(peer) =
    config |> client.with_max_response_bytes(50) |> client.connect
  let assert Error(client.ResponseTooLarge(50)) =
    client.listen(peer, [subscriptions.ToolsListChanged]) |> reason_support.of
  client.close(peer)
  http.stop(handler)
}

pub fn headers_over_the_http_limits_are_not_sent_test() {
  let assert Ok(endpoint) = client.endpoint("http://127.0.0.1:9/")
  let refusal = fn(headers) {
    let assert Ok(peer) =
      endpoint
      |> client.with_headers(fn() { headers })
      |> client.http
      |> client.connect
    let refused = client.discover(peer) |> reason_support.of
    client.close(peer)
    refused
  }
  let assert Error(client.InvalidConfig(client.Headers)) =
    refusal([#("x-large", string.repeat("x", 20_000))])
  let assert Error(client.InvalidConfig(client.Headers)) =
    refusal(
      list.repeat("x", 200)
      |> list.index_map(fn(value, at) { #("x-" <> int.to_string(at), value) }),
    )
}

// --- input rounds ------------------------------------------------------------

fn continuation_server() -> #(
  server.Server(Nil),
  tool.Definition(String, String),
) {
  let definition = tool.define("continue-echo", named_input(), codec.string())
  let bound =
    definition
    |> tool.handle_call(fn(call, name) {
      case dict.is_empty(tool.input_responses(call)) {
        True ->
          Ok(
            tool.request_input(
              dict.from_list([
                #(
                  "choice",
                  tool.InputRequest(
                    tool.Elicitation,
                    value.Object([
                      #("message", value.String("Continue?")),
                      #(
                        "requestedSchema",
                        value.Object([#("type", value.String("object"))]),
                      ),
                    ]),
                  ),
                ),
              ]),
            ),
          )
        False ->
          Ok(
            tool.complete_with_content("continued " <> name, [
              content.text("rich continuation"),
            ]),
          )
      }
    })
  #(server.new([bound]), definition)
}

pub fn discovered_and_typed_tool_continuations_retain_state_test() {
  let #(service, definition) = continuation_server()
  let #(handler, url) = start_http(service)
  let assert Ok(endpoint) = client.endpoint(url)
  let base = client.http(endpoint)

  // A client that advertises no input method sees no requests.
  let assert Ok(unconfigured) = client.connect(base)
  let assert Ok(client.InputRequired(_, unconfigured_requests)) =
    client.call(unconfigured, definition, "unconfigured")
  let assert True = dict.is_empty(unconfigured_requests)
  client.close(unconfigured)

  let assert Ok(peer) =
    base
    |> client.with_input_methods([tool.Elicitation])
    |> client.connect
  let assert Ok([declaration]) = client.list_tools(peer)
  let assert Ok(client.InputRequired(continuation, requests)) =
    client.call(peer, definition, "typed")
  let assert Ok(tool.InputRequest(tool.Elicitation, value.Object(params))) =
    dict.get(requests, "choice")
  let assert Ok(value.String("Continue?")) = list.key_find(params, "message")

  let assert Error(client.InvalidInputResponses) =
    client.resume(continuation, dict.new()) |> reason_support.of
  let assert Error(client.InvalidInputResponses) =
    client.resume(continuation, dict.from_list([#("wrong", json.object([]))]))
    |> reason_support.of
  let assert Error(client.InvalidInputResponses) =
    client.resume(
      continuation,
      dict.from_list([#("choice", json.string("no"))]),
    )
    |> reason_support.of

  let replies =
    dict.from_list([
      #(
        "choice",
        json.object([
          #("action", json.string("accept")),
          #("content", json.object([])),
        ]),
      ),
    ])
  let assert Ok(client.Succeeded("continued typed", [typed_block])) =
    client.resume(continuation, replies)
  let assert True = typed_block == content.text("rich continuation")

  let assert Ok(client.InputRequired(dynamic_continuation, _)) =
    client.call_discovered(
      peer,
      declaration,
      value.Object([#("name", value.String("dynamic"))]),
    )
  let assert Ok(client.Succeeded(Some(value.String("continued dynamic")), [_])) =
    client.resume(dynamic_continuation, replies)
  client.close(peer)
  http.stop(handler)
}

fn input_peer(methods: List(tool.InputMethod)) -> client.Client {
  let assert Ok(peer) =
    client.command("python3", ["test/fixtures/stdio/input-required-peer.py"])
    |> client.stdio
    |> client.with_input_methods(methods)
    |> client.connect
  peer
}

pub fn input_required_accepts_state_only_and_rejects_empty_result_test() {
  let peer = input_peer([])
  let state_only =
    tool.define("state-only", test_codec.no_input(), codec.string())
  let assert Ok(client.InputRequired(continuation, requests)) =
    client.call(peer, state_only, Nil)
  let assert True = dict.is_empty(requests)
  let assert Ok(client.Succeeded("resumed", [])) =
    client.resume(continuation, dict.new())

  let empty =
    tool.define("empty-requests", test_codec.no_input(), codec.string())
  let assert Ok(client.InputRequired(empty_continuation, empty_requests)) =
    client.call(peer, empty, Nil)
  let assert True = dict.is_empty(empty_requests)
  let assert Ok(client.Succeeded("resumed empty", [])) =
    client.resume(empty_continuation, dict.new())

  // An input_required result needs inputRequests or requestState.
  let invalid = tool.define("invalid", test_codec.no_input(), codec.string())
  let assert Error(client.MalformedResponse(_)) =
    client.call(peer, invalid, Nil) |> reason_support.of
  client.close(peer)
}

pub fn content_only_continuation_test() {
  let peer = input_peer([tool.Roots])
  let definition = tool.define_content("content-only", test_codec.no_input())
  let assert Ok(client.InputRequired(continuation, requests)) =
    client.call(peer, definition, Nil)
  let assert Ok(tool.InputRequest(tool.Roots, value.Object([]))) =
    dict.get(requests, "root")
  let replies =
    dict.from_list([
      #("root", json.object([#("roots", json.preprocessed_array([]))])),
    ])
  let assert Ok(client.Succeeded([block], _)) =
    client.resume(continuation, replies)
  let assert True = block == content.text("content resumed")
  client.close(peer)
}

pub fn unadvertised_input_method_is_unsupported_test() {
  let peer = input_peer([tool.Elicitation])
  let definition = tool.define_content("content-only", test_codec.no_input())
  let assert Error(client.UnsupportedInputRequest("roots/list")) =
    client.call(peer, definition, Nil) |> reason_support.of
  client.close(peer)
}

pub fn non_object_arguments_are_invalid_test() {
  // Arguments that are not a JSON object fail before anything is sent.
  let peer = testing.connect(server.new([]), Nil)
  let declaration = tool.declaration(echo_definition())
  let assert Error(client.InvalidArguments(_)) =
    client.call_discovered(peer, declaration, value.Bool(True))
    |> reason_support.of
  let assert Error(client.InvalidArguments(_)) =
    client.call_discovered(peer, declaration, value.Null) |> reason_support.of
  client.close(peer)
}

// --- discovery ---------------------------------------------------------------

pub fn discover_reports_server_fields_test() {
  let service =
    server.new([echo_definition() |> tool.handle(Ok)])
    |> server.with_info("relay-test", "1.2.3")
    |> server.with_instructions("Call echo.")
  let peer = testing.connect(service, Nil)
  let assert Ok(discovery) = client.discover(peer)
  let assert Some(client.ServerInfo("relay-test", "1.2.3")) =
    discovery.server_info
  let assert Some("Call echo.") = discovery.instructions
  let assert True = list.contains(discovery.supported_versions, "2026-07-28")
  let assert True = client.has_capability(discovery, "tools")
  let assert False = client.has_capability(discovery, "no-such-capability")
  client.close(peer)
}

pub fn discover_without_2026_07_28_is_unsupported_version_test() {
  let assert Ok(peer) =
    client.connect(answering_peer(
      "{\"supportedVersions\":[\"2025-11-25\"],\"capabilities\":{}}",
    ))
  let assert Error(client.UnsupportedVersion(["2025-11-25"])) =
    client.discover(peer) |> reason_support.of
  client.close(peer)
}

pub fn http_client_uses_explicit_ca_for_tls_test() {
  let assert Ok(handler) =
    http.start(
      http.new(local_server(process.new_subject()))
      |> http.with_tls(
        "test/fixtures/tls/localhost.crt",
        "test/fixtures/tls/localhost.key",
      ),
    )
  let url = "https://localhost:" <> int.to_string(http.port(handler)) <> "/"
  let assert Ok(endpoint) = client.endpoint(url)
  let assert Ok(untrusted) = client.connect(client.http(endpoint))
  let assert Error(_) = client.discover(untrusted)
  client.close(untrusted)
  let assert Ok(trusted) =
    endpoint
    |> trusting("test/fixtures/tls/root-ca.crt")
    |> client.http
    |> client.connect
  let assert Ok(discovery) = client.discover(trusted)
  let assert True = list.contains(discovery.supported_versions, "2026-07-28")
  client.close(trusted)
  http.stop(handler)
}

// --- listening ---------------------------------------------------------------

pub fn http_subscription_receives_requested_list_change_test() {
  let watched =
    resources.static("memory://watched", "watched", fn(_context, uri) {
      Ok([content.text_resource(uri, "watched")])
    })
  let #(handler, url) =
    start_http(server.new([]) |> server.with_resources([watched]))
  let peer = connect_url(url)

  // A raw client that disconnects after the first event.
  let raw_body =
    json.object([
      #("jsonrpc", json.string("2.0")),
      #("id", json.string("raw-subscription-probe")),
      #("method", json.string("subscriptions/listen")),
      #(
        "params",
        json.object([
          #(
            "_meta",
            json.object([
              #(
                "io.modelcontextprotocol/protocolVersion",
                json.string("2026-07-28"),
              ),
              #("io.modelcontextprotocol/clientCapabilities", json.object([])),
            ]),
          ),
          #(
            "notifications",
            json.object([#("toolsListChanged", json.bool(True))]),
          ),
        ]),
      ),
    ])
    |> json.to_string
  let assert Ok(200) =
    disconnect_after_first_sse_event(
      http.port(handler),
      "POST",
      [
        #("Accept", "text/event-stream"),
        #("MCP-Protocol-Version", "2026-07-28"),
        #("Mcp-Method", "subscriptions/listen"),
      ],
      <<raw_body:utf8>>,
    )

  let assert Ok(subscription) =
    client.listen(peer, [
      subscriptions.ToolsListChanged,
      subscriptions.ResourceUpdated("memory://watched"),
    ])
  let assert True =
    list.contains(
      client.listening(subscription),
      subscriptions.ToolsListChanged,
    )
  let assert True =
    list.contains(
      client.listening(subscription),
      subscriptions.ResourceUpdated("memory://watched"),
    )
  // Nothing yet.
  let assert Ok(None) =
    client.next_notification(subscription, duration.milliseconds(100))

  let late =
    tool.define("late-bound", named_input(), codec.string())
    |> tool.with_description("Registered after HTTP listener startup")
  let assert Ok(Nil) =
    http.register_tool(handler, late |> tool.handle(fn(_) { Ok("arrived") }))
  let assert Ok(Some(subscriptions.ToolsListChanged)) =
    client.next_notification(subscription, duration.seconds(1))

  let other = connect_url(url)
  let assert Ok(listed) = client.list_tools(other)
  let assert True =
    list.any(listed, fn(declaration) {
      declaration.name == "late-bound"
      && declaration.description
      == Some("Registered after HTTP listener startup")
    })
  let assert Ok(client.Succeeded("arrived", _)) =
    client.call(other, late, "caller")

  http.notify(handler, subscriptions.ResourceUpdated("memory://watched"))
  let assert Ok(Some(subscriptions.ResourceUpdated("memory://watched"))) =
    client.next_notification(subscription, duration.seconds(1))

  let assert True = http.unregister_tool(handler, "late-bound")
  let assert Ok(Some(subscriptions.ToolsListChanged)) =
    client.next_notification(subscription, duration.seconds(1))
  let assert Ok(after_removal) = client.list_tools(other)
  let assert False =
    list.any(after_removal, fn(declaration) { declaration.name == "late-bound" })

  client.close(other)
  client.close_subscription(subscription)
  client.close(peer)
  http.stop(handler)
}

pub fn http_subscription_from_empty_registry_honors_first_tool_change_test() {
  assert_subscription_reconciles_tool_change(server.new([]), "first-tool")
}

pub fn http_subscription_reconciles_change_during_establishment_test() {
  assert_subscription_reconciles_tool_change(
    local_server(process.new_subject()),
    "racing-tool",
  )
}

// Starts a worker that runs `change` while the first request's context is
// being built, then releases that request and every later one.
fn gated_context(
  change: fn(http.Handler(Nil)) -> a,
) -> #(fn(http.Handler(Nil)) -> Nil, fn() -> Nil, Subject(a)) {
  let worker_ready = process.new_subject()
  let changed = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let command = process.new_subject()
      let start = process.new_subject()
      process.send(worker_ready, #(command, start))
      let assert Ok(handler) = process.receive(command, within: 3000)
      let assert Ok(release) = process.receive(start, within: 3000)
      process.send(changed, change(handler))
      process.send(release, Nil)
      context_gate(start)
    })
  let assert Ok(#(command, start)) = process.receive(worker_ready, within: 3000)
  let context = fn() {
    let released = process.new_subject()
    process.send(start, released)
    let _ = process.receive(released, within: 3000)
    Nil
  }
  #(fn(handler) { process.send(command, handler) }, context, changed)
}

fn context_gate(start: Subject(Subject(Nil))) -> Nil {
  case process.receive(start, within: 3000) {
    Ok(release) -> {
      process.send(release, Nil)
      context_gate(start)
    }
    Error(_) -> Nil
  }
}

fn start_gated(
  service: server.Server(Nil),
  context: fn() -> Nil,
) -> http.Handler(Nil) {
  let assert Ok(handler) =
    http.start(
      http.new_with_context(service, fn(_request) {
        context()
        Ok(Nil)
      }),
    )
  handler
}

fn assert_subscription_reconciles_tool_change(
  initial: server.Server(Nil),
  late_name: String,
) -> Nil {
  let late =
    tool.define(late_name, named_input(), codec.string())
    |> tool.with_description("Registered during subscription establishment")
    |> tool.handle(fn(_) { Ok("arrived") })
  let #(arm, context, changed) =
    gated_context(fn(handler) { http.register_tool(handler, late) })
  let handler = start_gated(initial, context)
  arm(handler)
  let peer = connect_url(url_of(handler))
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let assert Ok(Ok(Nil)) = process.receive(changed, within: 3000)
  let assert [subscriptions.ToolsListChanged] = client.listening(subscription)
  let assert Ok(Some(subscriptions.ToolsListChanged)) =
    client.next_notification(subscription, duration.seconds(1))
  let other = connect_url(url_of(handler))
  let assert Ok(listed) = client.list_tools(other)
  let assert True =
    list.any(listed, fn(declaration) { declaration.name == late_name })
  client.close(other)
  client.close_subscription(subscription)
  client.close(peer)
  http.stop(handler)
}

pub fn http_subscription_reconciles_same_name_replacement_during_establishment_test() {
  let definition = tool.define("replace-me", named_input(), codec.string())
  let old =
    definition
    |> tool.with_description("old metadata")
    |> tool.handle(fn(_) { Ok("old handler") })
  let replacement =
    definition
    |> tool.with_description("replacement metadata")
    |> tool.handle(fn(_) { Ok("replacement handler") })
  let #(arm, context, changed) =
    gated_context(fn(handler) {
      let removed = http.unregister_tool(handler, "replace-me")
      let registered = http.register_tool(handler, replacement)
      #(removed, registered)
    })
  let handler = start_gated(server.new([old]), context)
  arm(handler)
  let peer = connect_url(url_of(handler))
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let assert Ok(#(True, Ok(Nil))) = process.receive(changed, within: 3000)
  let assert Ok(Some(subscriptions.ToolsListChanged)) =
    client.next_notification(subscription, duration.seconds(1))
  let other = connect_url(url_of(handler))
  let assert Ok([listed]) = client.list_tools(other)
  let assert Some("replacement metadata") = listed.description
  let assert Ok(client.Succeeded("replacement handler", _)) =
    client.call(other, definition, "replacement caller")
  client.close(other)
  client.close_subscription(subscription)
  client.close(peer)
  http.stop(handler)
}

pub fn http_subscription_after_registry_churn_reconciles_current_state_test() {
  let #(handler, url) = start_http(server.new([]))
  churn(handler, 128)
  let peer = connect_url(url)
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let assert [subscriptions.ToolsListChanged] = client.listening(subscription)
  client.close_subscription(subscription)
  client.close(peer)
  http.stop(handler)
}

fn churn(handler: http.Handler(Nil), remaining: Int) -> Nil {
  case remaining <= 0 {
    True -> Nil
    False -> {
      let name = "churn-" <> int.to_string(remaining)
      let assert Ok(Nil) =
        http.register_tool(
          handler,
          tool.define(name, named_input(), codec.string()) |> tool.handle(Ok),
        )
      let assert True = http.unregister_tool(handler, name)
      churn(handler, remaining - 1)
    }
  }
}

// When the endpoint ends a subscription, here because its events outgrow
// the response limit, the response completes with its final chunk; its head
// said `connection: close`, so no client reuses the connection.
pub fn http_subscription_ended_by_the_endpoint_completes_its_response_test() {
  let #(handler, url) =
    start_http_with(
      http.new(server.new([]))
      |> http.with_max_response_bytes(400),
    )
  let peer = connect_url(url)
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  list.each(["one", "two", "three", "four"], fn(name) {
    let assert Ok(Nil) =
      http.register_tool(
        handler,
        tool.define(name, named_input(), codec.string()) |> tool.handle(Ok),
      )
  })
  let assert Error(ended) = await_end(subscription, 3)
  let assert client.ConnectionClosed(client.Completed) = client.reason(ended)
  client.close(peer)
  http.stop(handler)
}

fn await_end(
  subscription: client.Subscription,
  seconds: Int,
) -> Result(Nil, client.Error) {
  let elapsed = process.new_subject()
  process.send_after(elapsed, seconds * 1000, Nil)
  end_before(subscription, elapsed)
}

fn end_before(
  subscription: client.Subscription,
  elapsed: Subject(Nil),
) -> Result(Nil, client.Error) {
  case process.receive(elapsed, 0) {
    Ok(Nil) -> Ok(Nil)
    Error(Nil) ->
      case client.next_notification(subscription, duration.seconds(1)) {
        Ok(_) -> end_before(subscription, elapsed)
        Error(error) -> Error(error)
      }
  }
}

// A streamed call's head says `connection: close`. Gun once ended such a
// response on its own 15 s graceful-close timer; only the call's deadline
// may end it now. gleeunit stops a plain test after 5 s; this allows 60 s.
pub fn http_streamed_call_outlives_the_peer_graceful_close_window_test_() {
  #(atom.create("timeout"), 60, fn() {
    let long =
      tool.define("long", named_input(), codec.string())
      |> tool.handle(fn(name) {
        process.sleep(17_000)
        Ok("done " <> name)
      })
    let #(handler, url) =
      start_http_with(
        http.new(server.new([long]))
        |> http.with_request_timeout(duration.seconds(40))
        |> http.with_sse_keepalive(duration.seconds(1)),
      )
    let assert Ok(endpoint) = client.endpoint(url)
    let config = client.http(endpoint)
    let assert Ok(peer) =
      config |> client.with_timeout(duration.seconds(40)) |> client.connect
    let assert Ok(client.Succeeded("done Ada", _)) =
      client.call(
        peer,
        tool.define("long", named_input(), codec.string()),
        "Ada",
      )
    client.close(peer)
    http.stop(handler)
  })
}

// gleeunit stops a plain test after 5 s; this generator form allows 60 s.
pub fn http_subscription_outlives_the_peer_graceful_close_window_test_() {
  #(atom.create("timeout"), 60, fn() {
    let #(handler, url) =
      start_http_with(
        http.new(server.new([]))
        |> http.with_sse_keepalive(duration.seconds(1)),
      )
    let peer = connect_url(url)
    let assert Ok(subscription) =
      client.listen(peer, [subscriptions.ToolsListChanged])
    // Twenty idle seconds: the stream carries only keepalive comments.
    hold_idle(subscription, 20)
    let late =
      tool.define("late", named_input(), codec.string())
      |> tool.handle(fn(_) { Ok("late") })
    let assert Ok(Nil) = http.register_tool(handler, late)
    let assert Ok(subscriptions.ToolsListChanged) =
      await_notification(subscription, 3)
    client.close_subscription(subscription)
    client.close(peer)
    http.stop(handler)
  })
}

fn hold_idle(subscription: client.Subscription, seconds: Int) -> Nil {
  let elapsed = process.new_subject()
  process.send_after(elapsed, seconds * 1000, Nil)
  wait_idle(subscription, elapsed)
}

fn wait_idle(subscription: client.Subscription, elapsed: Subject(Nil)) -> Nil {
  case process.receive(elapsed, 0) {
    Ok(Nil) -> Nil
    Error(Nil) -> {
      let assert Ok(None) =
        client.next_notification(subscription, duration.seconds(1))
      wait_idle(subscription, elapsed)
    }
  }
}

// A keepalive comment ends a `next_notification` wait early with `Ok(None)`.
fn await_notification(
  subscription: client.Subscription,
  seconds: Int,
) -> Result(subscriptions.Notification, Nil) {
  let elapsed = process.new_subject()
  process.send_after(elapsed, seconds * 1000, Nil)
  next_before(subscription, elapsed)
}

fn next_before(
  subscription: client.Subscription,
  elapsed: Subject(Nil),
) -> Result(subscriptions.Notification, Nil) {
  case process.receive(elapsed, 0) {
    Ok(Nil) -> Error(Nil)
    Error(Nil) ->
      case client.next_notification(subscription, duration.seconds(1)) {
        Ok(Some(notification)) -> Ok(notification)
        Ok(None) -> next_before(subscription, elapsed)
        Error(_) -> Error(Nil)
      }
  }
}

// An SSE keepalive comment is not an answer to the wait: the client keeps
// waiting for the rest of the requested time, so a notification that follows
// a keepalive within that time is returned.
pub fn http_subscription_keepalive_keeps_the_remaining_wait_test() {
  let port = keepalive_before_notification_server(100)
  let peer = connect_url("http://127.0.0.1:" <> int.to_string(port) <> "/")
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let event = client.next_notification(subscription, duration.seconds(2))
  client.close_subscription(subscription)
  client.close(peer)
  let assert Ok(Some(subscriptions.ToolsListChanged)) = event
}

pub fn http_subscription_fails_when_the_endpoint_stops_test() {
  let entered = process.new_subject()
  let assert Ok(handler) =
    http.start(
      http.new_with_context(server.new([]), fn(_request) {
        let release = process.new_subject()
        process.send(entered, release)
        let _ = process.receive(release, within: 3000)
        Ok(Nil)
      })
      |> http.with_request_timeout(duration.seconds(1)),
    )
  let peer = connect_url(url_of(handler))
  let result = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      process.send(
        result,
        client.listen(peer, [subscriptions.ToolsListChanged]),
      )
    })
  let assert Ok(release) = process.receive(entered, within: 3000)
  http.stop(handler)
  process.send(release, Nil)
  let assert Ok(Error(_)) = process.receive(result, within: 5000)
  client.close(peer)
}

// --- stdio -------------------------------------------------------------------

pub fn stdio_client_uses_typed_request_surface_test() {
  let peer = connect_runner()
  let assert Ok(discovery) = client.discover(peer)
  let assert True = list.contains(discovery.supported_versions, "2026-07-28")
  let greet = tool.define("greet", named_input(), codec.string())
  let assert Ok(client.Succeeded("child-server: hello stdio", [block])) =
    client.call(peer, greet, "stdio")
  let assert True = block == content.text("child-server: hello stdio")
  client.close(peer)
}

@external(erlang, "relay_stdio_env_ffi", "putenv")
fn putenv(name: String, value: String) -> Nil

pub fn stdio_child_gets_only_allowed_and_explicit_variables_test() {
  // A secret in this VM's environment must not reach the child.
  putenv("RELAY_TEST_SECRET", "s3cret")
  let config =
    runner()
    |> client.with_environment([#("RELAY_TEST_EXTRA", "given")])
    |> client.stdio
  let assert Ok(peer) = client.connect(config)
  let env = tool.define("env", named_input(), codec.string())
  let assert Ok(client.Succeeded("(unset)", _)) =
    client.call(peer, env, "RELAY_TEST_SECRET")
  let assert Ok(client.Succeeded("given", _)) =
    client.call(peer, env, "RELAY_TEST_EXTRA")
  // An allow-listed variable is inherited.
  let assert Ok(client.Succeeded(path, _)) = client.call(peer, env, "PATH")
  assert path != "(unset)"
  client.close(peer)
}

@external(erlang, "relay_stdio_env_ffi", "windows_unset")
fn windows_unset(
  inherited: List(#(String, String)),
  added: List(#(String, String)),
) -> List(String)

pub fn windows_child_keeps_allowed_variables_in_any_case_test() {
  // Windows variable names ignore case and keep the spelling they were set
  // with, so `Path` and `SystemRoot` are the allow-listed PATH and
  // SYSTEMROOT. An added `path` replaces the inherited `Path`.
  let unset =
    windows_unset(
      [
        #("Path", "C:\\Windows"),
        #("SystemRoot", "C:\\Windows"),
        #("Secret_Token", "s3cret"),
        #("Extra", "old"),
      ],
      [#("EXTRA", "new")],
    )
  assert unset == ["Secret_Token"]
}

pub fn a_variable_name_with_an_equals_sign_is_refused_test() {
  let assert Error(error) =
    runner()
    |> client.with_environment([#("A=B", "value")])
    |> client.stdio
    |> client.connect
  assert client.reason(error) == client.InvalidConfig(client.Environment)
}

pub fn stdio_client_redacts_its_command_test() {
  let command =
    client.command("./test/fixtures/stdio/relay-stdio", ["secret-token"])
    |> client.with_environment([#("SECRET_NAME", "secret-value")])
  let config = client.stdio(command)
  let assert Ok(peer) = client.connect(config)
  let printed = [
    string.inspect(command),
    string.inspect(config),
    string.inspect(peer),
  ]
  assert list.filter(printed, fn(text) {
      string.contains(text, "relay-stdio")
      || string.contains(text, "secret-token")
      || string.contains(text, "SECRET_NAME")
      || string.contains(text, "secret-value")
    })
    == []
  client.close(peer)
}

pub fn stdio_client_subscriptions_retain_ack_and_notifications_test() {
  let assert Ok(peer) =
    client.command("./test/fixtures/stdio/subscription-peer", [])
    |> client.stdio
    |> client.connect
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let assert [subscriptions.ToolsListChanged] = client.listening(subscription)
  let assert Ok(Some(subscriptions.ToolsListChanged)) =
    client.next_notification(subscription, duration.seconds(1))
  client.close_subscription(subscription)
  client.close(peer)
}

pub fn stdio_listen_on_a_relay_server_test() {
  let peer = connect_runner()
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let assert [subscriptions.ToolsListChanged] = client.listening(subscription)
  let assert Ok(None) =
    client.next_notification(subscription, duration.milliseconds(100))
  // The stream stays open; other requests continue.
  let assert Ok(_) = client.discover(peer)
  client.close_subscription(subscription)
  client.close(peer)
}

pub fn stdio_client_preserves_frozen_declaration_fields_test() {
  let assert Ok(peer) =
    client.command("./test/fixtures/stdio/declaration-peer", [])
    |> client.stdio
    |> client.connect
  let assert Ok([declared]) = client.list_tools(peer)
  let assert Ok([resource]) = client.list_resources(peer)
  let assert Ok([template]) = client.list_resource_templates(peer)
  let assert Ok([prompt]) = client.list_prompts(peer)
  client.close(peer)

  let assert "annotated" = declared.name
  let assert Some("Annotated tool") = declared.title
  let assert tool.ToolAnnotations(
    Some("Safe lookup"),
    Some(True),
    Some(False),
    Some(True),
    Some(False),
  ) = declared.annotations
  let assert [
    content.Icon(
      "https://example.test/tool.svg",
      Some("image/svg+xml"),
      ["any"],
      Some(content.DarkTheme),
    ),
  ] = declared.icons
  let assert Some(value.Object([#("type", value.String("string"))])) =
    declared.output_schema
  let assert [#("vendor", value.String("fixture"))] = declared.meta

  let assert Some(content.Annotations(
    [content.UserRole],
    Some(0.5),
    Some("2026-09-22T00:00:00Z"),
  )) = resource.annotations
  let assert [content.Icon(_, None, ["48x48"], Some(content.LightTheme))] =
    resource.icons
  let assert Some(12) = resource.size

  let assert "memory://annotated/{name}" = template.uri_template
  let assert [_] = template.icons
  let assert [] = prompt.arguments
  let assert [content.Icon(_, None, [], Some(content.DarkTheme))] = prompt.icons
}

pub fn stdio_subscription_is_ordered_cancellable_and_timeout_safe_test() {
  let assert Ok(peer) =
    client.command("./test/fixtures/stdio/subscription-lifecycle-peer", [])
    |> client.stdio
    |> client.connect
  let requested = [
    subscriptions.ToolsListChanged,
    subscriptions.PromptsListChanged,
  ]
  let assert Ok(first) = client.listen(peer, requested)
  let assert Ok(second) = client.listen(peer, requested)

  let assert Ok(None) =
    client.next_notification(first, duration.milliseconds(300))
  let assert Ok(Some(subscriptions.ToolsListChanged)) =
    client.next_notification(second, duration.seconds(1))
  let assert Ok(Some(subscriptions.PromptsListChanged)) =
    client.next_notification(second, duration.seconds(1))

  // Closing tells the peer, which only then answers discovery.
  client.close_subscription(second)
  let assert Ok(discovery) = client.discover(peer)
  let assert Some(client.ServerInfo("lifecycle-peer", "1")) =
    discovery.server_info
  let assert Error(_) =
    client.next_notification(second, duration.milliseconds(100))
  client.close_subscription(first)
  client.close(peer)
}

pub fn stdio_client_handles_child_exit_and_repeated_close_test() {
  let assert Ok(peer) =
    client.command("/bin/sh", ["-c", "exit 3"])
    |> client.stdio
    |> client.connect
  let assert Error(_) = client.discover(peer)
  client.close(peer)
  client.close(peer)
}

pub fn stdio_child_exit_mid_call_ends_the_client_test() {
  let assert Ok(peer) =
    client.command("/bin/sh", ["-c", "IFS= read -r request; exit 0"])
    |> client.stdio
    |> client.connect
  let assert Error(client.ClientClosed(client.MaybeSent)) =
    client.discover(peer) |> reason_support.of
  client.close(peer)
}

pub fn stdio_timeout_is_timed_out_test() {
  let assert Ok(peer) =
    client.stdio(runner())
    |> client.with_timeout(duration.milliseconds(300))
    |> client.connect
  let started = monotonic_ms()
  let assert Error(client.TimedOut(client.MaybeSent)) =
    client.call(peer, runner_property_definition("slow", "ms"), 2000)
    |> reason_support.of
  let assert True = monotonic_ms() - started < 1800
  client.close(peer)
}

pub fn stdio_pending_call_limit_test() {
  let assert Ok(peer) =
    runner()
    |> client.with_max_pending_calls(1)
    |> client.stdio
    |> client.connect
  // Wait until the child answers before loading it.
  let assert Ok(_) = client.discover(peer)
  let slow = runner_property_definition("slow", "ms")
  let results = process.new_subject()
  // One call in flight for 600 ms, one waiting behind it, then two more
  // beyond the limit while both still wait.
  list.each([1, 2, 3, 4], fn(index) {
    let _ =
      process.spawn(fn() {
        process.send(results, #(index, client.call(peer, slow, 600)))
      })
    process.sleep(60)
  })
  let outcomes =
    list.map([1, 2, 3, 4], fn(_) {
      let assert Ok(outcome) = process.receive(results, 5000)
      outcome
    })
    |> list.sort(fn(left, right) { int.compare(left.0, right.0) })
  let assert [
    #(1, Ok(client.Succeeded("slow response", _))),
    #(2, Ok(client.Succeeded("slow response", _))),
    #(3, Error(busy_3)),
    #(4, Error(busy_4)),
  ] = outcomes
  let assert client.TooManyPendingCalls(1) = client.reason(busy_3)
  let assert client.TooManyPendingCalls(1) = client.reason(busy_4)
  client.close(peer)
}

pub fn stdio_client_concurrent_close_is_safe_test() {
  let peer = connect_runner()
  let finished = process.new_subject()
  let _ =
    process.spawn(fn() {
      client.close(peer)
      process.send(finished, Nil)
    })
  let _ =
    process.spawn(fn() {
      client.close(peer)
      process.send(finished, Nil)
    })
  let assert Ok(Nil) = process.receive(finished, within: 3000)
  let assert Ok(Nil) = process.receive(finished, within: 3000)
}

pub fn stdio_tool_call_close_is_a_closed_client_test() {
  let peer = input_peer([])
  let definition = tool.define("slow", test_codec.no_input(), codec.string())
  let done = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(done, client.call(peer, definition, Nil))
    })
  process.sleep(100)
  client.close(peer)
  let assert Ok(Error(error)) = process.receive(done, within: 3000)
  let assert client.ClientClosed(client.MaybeSent) = client.reason(error)
}

// --- relay/testing -----------------------------------------------------------

pub fn testing_connect_serves_every_operation_test() {
  let peer = testing.connect(local_server(process.new_subject()), Nil)
  let assert Ok(client.Succeeded("hello in-process", _)) =
    client.call(peer, echo_definition(), "in-process")
  let assert Ok(tools) = client.list_tools(peer)
  let assert 108 = list.length(tools)
  let assert Ok([content.TextResourceContents(_, "template resource", _, _)]) =
    client.read_resource(peer, "memory://client/ada")
  let assert Ok(prompts.PromptResult(Some("client prompt"), [_], _)) =
    client.get_prompt(peer, "client-prompt", dict.new())
  let assert Ok(completion.Values(["ad-next"], _, _)) =
    client.complete(
      peer,
      completion.Request(
        completion.ResourceReference("memory://client/{name}"),
        "name",
        "ad",
        dict.from_list([#("other", "known")]),
      ),
    )
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let assert [subscriptions.ToolsListChanged] = client.listening(subscription)
  let assert Ok(None) =
    client.next_notification(subscription, duration.milliseconds(100))
  client.close_subscription(subscription)
  client.close(peer)
}

// --- error correlation -------------------------------------------------------

// Runs `act` and returns its result with the correlations of the
// `[relay, client, call]` events the client labelled `label` emitted, in
// order.
fn with_call_events(
  label: String,
  act: fn() -> a,
) -> #(a, List(correlation.Correlation)) {
  let events = process.new_subject()
  let attachment =
    sinal.observe(telemetry.client_call_event(), fn(_measurements, meta) {
      case meta.client {
        Some(found) if found == label -> process.send(events, meta.correlation)
        _ -> Nil
      }
    })
  let outcome = act()
  let _ = sinal.detach(attachment)
  #(outcome, drain(events, []))
}

fn labelled(config: client.Config, label: String) -> client.Client {
  let assert Ok(peer) = client.connect(client.with_label(config, label))
  peer
}

fn labelled_url(url: String, label: String) -> client.Client {
  let assert Ok(endpoint) = client.endpoint(url)
  let config = client.http(endpoint)
  labelled(config, label)
}

fn text_of(error: client.Error) -> String {
  correlation.to_string(client.error_correlation(error))
}

fn protected_handler() -> #(http.Handler(Nil), String) {
  let assert Ok(resource) =
    authorization.protected_resource("https://mcp.example.test/mcp")
  let protection = authorization.protection(resource, [])
  let verifier = testing.verifier([])
  let assert Ok(handler) =
    http.start(
      http.new_protected(
        server.new([echo_definition() |> tool.handle(fn(n) { Ok("hi " <> n) })]),
        verifier,
        protection,
        fn(_request, grant) { Ok(authorization.grant_principal(grant)) },
      ),
    )
  #(handler, url_of(handler))
}

pub fn refused_call_exposes_the_correlation_the_server_logged_test() {
  let #(handler, url) = protected_handler()
  let rejected = process.new_subject()
  let rejections =
    sinal.observe(telemetry.http_rejected_event(), fn(_, meta) {
      process.send(rejected, meta.correlation)
    })
  let anonymous = labelled_url(url, "refused-minted")
  let tag = correlation.from_key("refused-tagged")

  // Untagged view: the correlation the client minted is the one its own call
  // event and the server's rejection event carry.
  let #(outcome, sent) =
    with_call_events("refused-minted", fn() { client.discover(anonymous) })
  let assert Error(first) = outcome
  let assert client.HttpStatus(401, Some(_)) = client.reason(first)
  let assert [call] = sent
  let assert True = client.error_correlation(first) == call

  // A second refused call through the same view is a different call.
  let assert Error(second) = client.discover(anonymous)
  let assert False = text_of(second) == text_of(first)

  // Tagged view: the caller's own correlation comes back.
  let assert Error(tagged) =
    client.discover(client.with_correlation(anonymous, tag))
  let assert True = client.error_correlation(tagged) == tag

  let _ = sinal.detach(rejections)
  let assert [seen_first, seen_second, seen_tagged] = drain(rejected, [])
  let assert True = seen_first == client.error_correlation(first)
  let assert True = seen_second == client.error_correlation(second)
  let assert True = seen_tagged == tag

  // A refused `listen` carries its correlation too.
  let assert Error(refused_listen) = client.listen(anonymous, [])
  let assert client.HttpStatus(401, _) = client.reason(refused_listen)
  let listened = client.error_correlation(refused_listen)
  let assert True = listened == client.error_correlation(refused_listen)
  client.close(anonymous)
  http.stop(handler)
}

pub fn rpc_error_exposes_the_call_correlation_test() {
  let observed_by_server = process.new_subject()
  let probe =
    tool.define("probe", test_codec.no_input(), codec.string())
    |> tool.handle_call(fn(call, _) {
      process.send(observed_by_server, tool.correlation(call))
      Ok(tool.complete("ok"))
    })
  let peer =
    client.in_process(server.new([probe]), Nil)
    |> labelled("rpc-error")

  // In process and over HTTP, an unknown tool is a JSON-RPC error.
  let #(outcome, sent) =
    with_call_events("rpc-error", fn() {
      client.call(peer, echo_definition(), "nobody")
    })
  let assert Error(error) = outcome
  let assert client.RpcError(-32_602, ..) = client.reason(error)
  let assert [call] = sent
  let assert True = client.error_correlation(error) == call

  let tag = correlation.from_key("rpc-tagged")
  let assert Error(tagged) =
    client.call(client.with_correlation(peer, tag), echo_definition(), "x")
  let assert True = client.error_correlation(tagged) == tag

  // A call the server accepts reaches the handler under the same value.
  let probe_definition =
    tool.define("probe", test_codec.no_input(), codec.string())
  let assert Ok(client.Succeeded("ok", _)) =
    client.call(client.with_correlation(peer, tag), probe_definition, Nil)
  let assert Ok(seen) = process.receive(observed_by_server, 1000)
  let assert True = seen == tag
  client.close(peer)

  let #(handler, url) = start_http(server.new([]))
  let http_peer = labelled_url(url, "rpc-error-http")
  let #(outcome, sent) =
    with_call_events("rpc-error-http", fn() {
      client.call(http_peer, echo_definition(), "nobody")
    })
  let assert Error(over_http) = outcome
  let assert client.RpcError(..) = client.reason(over_http)
  let assert [call] = sent
  let assert True = client.error_correlation(over_http) == call
  client.close(http_peer)
  http.stop(handler)
}

pub fn transport_failures_expose_the_call_correlation_test() {
  // Nothing listens: the connection fails before anything is sent.
  let unreachable = labelled_url("http://127.0.0.1:1/", "unreachable")
  let #(outcome, sent) =
    with_call_events("unreachable", fn() { client.discover(unreachable) })
  let assert Error(refused) = outcome
  let assert client.ConnectFailed(..) = client.reason(refused)
  let assert [call] = sent
  let assert True = client.error_correlation(refused) == call
  client.close(unreachable)

  // A stdio child that exits mid-call closes the connection.
  let exiting =
    labelled(
      client.command("/bin/sh", ["-c", "IFS= read -r request; exit 0"])
        |> client.stdio,
      "stdio-exit",
    )
  let #(outcome, sent) =
    with_call_events("stdio-exit", fn() { client.discover(exiting) })
  let assert Error(closed) = outcome
  let assert client.ClientClosed(client.MaybeSent) = client.reason(closed)
  let assert [call] = sent
  let assert True = client.error_correlation(closed) == call
  client.close(exiting)

  // A response over the limit.
  let #(handler, url) = start_http(server.new([]))
  let assert Ok(endpoint) = client.endpoint(url)
  let config = client.http(endpoint)
  let bounded = labelled(client.with_max_response_bytes(config, 8), "too-large")
  let #(outcome, sent) =
    with_call_events("too-large", fn() { client.discover(bounded) })
  let assert Error(large) = outcome
  let assert client.ResponseTooLarge(8) = client.reason(large)
  let assert [call] = sent
  let assert True = client.error_correlation(large) == call
  client.close(bounded)
  http.stop(handler)

  // Closing a client ends an in-flight call as cancelled; the tag returns.
  let observed = process.new_subject()
  let peer = testing.connect(local_server(observed), Nil)
  let tag = correlation.from_key("closed-in-flight")
  let done = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(
        done,
        client.call(
          client.with_correlation(peer, tag),
          slow_definition(),
          "in flight",
        ),
      )
    })
  process.sleep(200)
  client.close(peer)
  let assert Ok(Error(cancelled)) = process.receive(done, 1000)
  let assert client.ClientClosed(client.MaybeSent) = client.reason(cancelled)
  let assert True = client.error_correlation(cancelled) == tag
}

pub fn timeout_and_cancellation_expose_the_call_correlation_test() {
  let observed = process.new_subject()
  let #(handler, url) = start_http(local_server(observed))
  let peer = connect_url(url)

  // Deadline over HTTP.
  let tag = correlation.from_key("deadline")
  let assert Error(late) =
    peer
    |> client.with_correlation(tag)
    |> client.with_deadline(deadline.after(duration.milliseconds(200)))
    |> client.call(slow_definition(), "late")
  let assert client.DeadlinePassed(_) = client.reason(late)
  let assert True = client.error_correlation(late) == tag
  let assert Ok("cancelled") = process.receive(observed, 2000)

  // Cancellation over HTTP, with a minted correlation.
  let labelled_peer = labelled_url(url, "cancelled-http")
  let #(outcome, sent) =
    with_call_events("cancelled-http", fn() {
      use token <- cancellation.with_token
      let _ =
        process.spawn(fn() {
          process.sleep(300)
          cancellation.cancel(token)
        })
      labelled_peer
      |> client.with_cancellation(token)
      |> client.call(slow_definition(), "cancel me")
    })
  let assert Error(cancelled) = outcome
  let assert client.Cancelled(_) = client.reason(cancelled)
  let assert [call] = sent
  let assert True = client.error_correlation(cancelled) == call
  let assert Ok("cancelled") = process.receive(observed, 2000)
  client.close(labelled_peer)
  client.close(peer)
  http.stop(handler)

  // The same two outcomes in process.
  let local_observed = process.new_subject()
  let local = testing.connect(local_server(local_observed), Nil)
  let tag = correlation.from_key("deadline-local")
  let assert Error(local_late) =
    local
    |> client.with_correlation(tag)
    |> client.with_deadline(deadline.after(duration.milliseconds(200)))
    |> client.call(slow_definition(), "late")
  let assert client.DeadlinePassed(_) = client.reason(local_late)
  let assert True = client.error_correlation(local_late) == tag
  let outcome = {
    use token <- cancellation.with_token
    let _ =
      process.spawn(fn() {
        process.sleep(150)
        cancellation.cancel(token)
      })
    local
    |> client.with_correlation(tag)
    |> client.with_cancellation(token)
    |> client.call(slow_definition(), "cancel me")
  }
  let assert Error(local_cancelled) = outcome
  let assert client.Cancelled(_) = client.reason(local_cancelled)
  let assert True = client.error_correlation(local_cancelled) == tag
  client.close(local)

  // And over stdio: a timeout and a cancellation.
  let assert Ok(stdio) =
    client.stdio(runner())
    |> client.with_timeout(duration.milliseconds(300))
    |> client.connect
  let assert Error(stdio_late) =
    stdio
    |> client.with_correlation(tag)
    |> client.call(runner_property_definition("slow", "ms"), 2000)
  let assert client.TimedOut(client.MaybeSent) = client.reason(stdio_late)
  let assert True = client.error_correlation(stdio_late) == tag
  client.close(stdio)
  let stdio = connect_runner()
  let stdio_outcome = {
    use token <- cancellation.with_token
    let _ =
      process.spawn(fn() {
        process.sleep(150)
        cancellation.cancel(token)
      })
    stdio
    |> client.with_correlation(tag)
    |> client.with_cancellation(token)
    |> client.call(runner_property_definition("wait", "ms"), 3000)
  }
  let assert Error(stdio_cancelled) = stdio_outcome
  let assert client.Cancelled(_) = client.reason(stdio_cancelled)
  let assert True = client.error_correlation(stdio_cancelled) == tag
  client.close(stdio)
}

pub fn pending_call_overflow_exposes_the_call_correlation_test() {
  let assert Ok(peer) =
    runner()
    |> client.with_max_pending_calls(1)
    |> client.stdio
    |> client.connect
  let slow = runner_property_definition("slow", "ms")
  // `connect` does not wait for the runner to start; its first answer does.
  let assert Ok(_) = client.call(peer, slow, 0)
  let results = process.new_subject()
  list.each([1, 2, 3], fn(index) {
    let tag = correlation.from_key("pending-" <> int.to_string(index))
    let _ =
      process.spawn(fn() {
        process.send(results, #(
          index,
          tag,
          client.call(client.with_correlation(peer, tag), slow, 500),
        ))
      })
    process.sleep(60)
  })
  let outcomes =
    list.map([1, 2, 3], fn(_) {
      let assert Ok(outcome) = process.receive(results, 5000)
      outcome
    })
  let overflowed =
    list.filter_map(outcomes, fn(outcome) {
      case outcome {
        #(_, tag, Error(error)) ->
          case client.reason(error) {
            client.TooManyPendingCalls(1) ->
              Ok(client.error_correlation(error) == tag)
            _ -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })
  let assert [True] = overflowed
  client.close(peer)
}

pub fn errors_before_a_request_carry_a_correlation_test() {
  let peer = testing.connect(server.new([]), Nil)
  let tag = correlation.from_key("before-send")
  let tagged = client.with_correlation(peer, tag)

  // Arguments that are not an object, and a bad idempotency key.
  let declaration =
    tool.Declaration(
      name: "anything",
      title: None,
      description: None,
      input_schema: value.Object([]),
      output_schema: None,
      annotations: tool.ToolAnnotations(None, None, None, None, None),
      icons: [],
      meta: [],
    )
  let assert Error(arguments) =
    client.call_discovered(tagged, declaration, value.String("x"))
  let assert client.InvalidArguments(_) = client.reason(arguments)
  let assert True = client.error_correlation(arguments) == tag
  let assert Error(key) =
    client.discover(client.with_idempotency_key(tagged, "two words"))
  let assert client.InvalidArguments(_) = client.reason(key)
  let assert True = client.error_correlation(key) == tag
  let assert Error(listen_key) =
    client.listen(client.with_idempotency_key(tagged, "two words"), [])
  let assert client.InvalidArguments(_) = client.reason(listen_key)
  let assert True = client.error_correlation(listen_key) == tag
  let assert Error(raw) = client.call_raw(tagged, "tools/call", None, [])
  let assert client.InvalidArguments(_) = client.reason(raw)
  let assert True = client.error_correlation(raw) == tag

  // An untagged view still reports one, and each call has its own.
  let assert Error(first) = client.call_raw(peer, "tools/call", None, [])
  let assert Error(second) = client.call_raw(peer, "tools/call", None, [])
  let assert False = text_of(first) == text_of(second)
  let assert 32 = string.length(text_of(first))

  // `connect` and `http` fail before any call: the correlation is fresh.
  let assert Error(bad_url) = client.endpoint("ftp://x/")
  let assert client.InvalidConfig(client.Url) = client.reason(bad_url)
  let assert Ok(endpoint) = client.endpoint("http://127.0.0.1:1/")
  let config = client.http(endpoint)
  let assert Error(bad_setting) =
    client.connect(client.with_listing_limits(config, 0, 1))
  let assert client.InvalidConfig(client.ListingLimits) =
    client.reason(bad_setting)
  let assert False = text_of(bad_url) == text_of(bad_setting)
  client.close(peer)
}

pub fn failures_after_the_response_expose_the_call_correlation_test() {
  // The server's result does not match the shape the client decodes.
  let assert Ok(malformed) =
    client.connect(answering_peer("{\"unexpected\":true}"))
  let tag = correlation.from_key("malformed")
  let assert Error(wrong_shape) =
    client.list_tools(client.with_correlation(malformed, tag))
  let assert client.MalformedResponse(_) = client.reason(wrong_shape)
  let assert True = client.error_correlation(wrong_shape) == tag
  client.close(malformed)

  // A server without the revision.
  let assert Ok(old) =
    client.connect(answering_peer(
      "{\"supportedVersions\":[\"2025-11-25\"],\"capabilities\":{}}",
    ))
  let assert Error(unsupported) =
    client.discover(client.with_correlation(old, tag))
  let assert client.UnsupportedVersion(..) = client.reason(unsupported)
  let assert True = client.error_correlation(unsupported) == tag
  client.close(old)

  // A listing over its bound; every page shares the listing's correlation.
  let assert Ok(many) =
    client.connect(answering_peer("{\"tools\":[],\"nextCursor\":\"next\"}"))
  let assert Error(repeated) =
    client.list_tools(client.with_correlation(many, tag))
  let assert client.MalformedResponse(..) = client.reason(repeated)
  let assert True = client.error_correlation(repeated) == tag
  let assert Error(limited) =
    client.list_tools(client.with_correlation(
      {
        let assert Ok(unbounded) =
          client.connect(
            answering_peer(
              "{\"tools\":[{\"name\":\"a\",\"inputSchema\":{}}],\"nextCursor\":\"c\"}",
            )
            |> client.with_listing_limits(1, 1),
          )
        unbounded
      },
      tag,
    ))
  let assert client.ListingLimitExceeded(..) = client.reason(limited)
  let assert True = client.error_correlation(limited) == tag
  client.close(many)

  // A resume with the wrong answers, and an input method never advertised.
  let #(service, definition) = continuation_server()
  let #(handler, url) = start_http(service)
  let assert Ok(endpoint) = client.endpoint(url)
  let config = client.http(endpoint)
  let assert Ok(inputs) =
    config
    |> client.with_input_methods([tool.Elicitation])
    |> client.connect
  let assert Ok(client.InputRequired(continuation, _)) =
    client.call(client.with_correlation(inputs, tag), definition, "x")
  let assert Error(invalid) = client.resume(continuation, dict.new())
  let assert client.InvalidInputResponses(..) = client.reason(invalid)
  let assert True = client.error_correlation(invalid) == tag
  client.close(inputs)
  http.stop(handler)
}

pub fn test_errors_round_trip_their_reason_and_correlation_test() {
  let fresh = testing.error(client.HttpStatus(401, None))
  let assert client.HttpStatus(401, None) = client.reason(fresh)
  let assert client.Rejected = client.kind(fresh)
  let tag = correlation.from_key("built")
  let built = client.new_error(client.TimedOut(client.MaybeSent), tag)
  let assert client.TimedOut(client.MaybeSent) = client.reason(built)
  let assert True = client.error_correlation(built) == tag
  let assert False = text_of(fresh) == text_of(built)
}
