import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process
import gleam/http as gleam_http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleeunit/should
import http_gun
import http_gun/cancellation
import http_gun/config as gun_config
import http_gun/deadline
import http_gun/destination
import json/blueprint/codec
import mist
import relay/client
import relay/content
import relay/http
import relay/reason_support
import relay/resources
import relay/server
import relay/subscriptions
import relay/telemetry
import relay/testing
import relay/tool
import sinal
import sinal/correlation

// --- the raw HTTP client ------------------------------------------------------

@external(erlang, "relay_http_ffi", "request")
fn local_request(
  port: Int,
  method: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> Result(#(Int, List(#(String, String)), BitArray), String)

@external(erlang, "relay_http_ffi", "request_ipv6")
fn local_ipv6_request(
  port: Int,
  method: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> Result(#(Int, List(#(String, String)), BitArray), String)

@external(erlang, "relay_http_ffi", "disconnect_after_first_sse_event")
fn disconnect_after_first_sse_event(
  port: Int,
  method: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> Result(Int, String)

@external(erlang, "relay_http_ffi", "send_and_hold")
fn send_and_hold(
  port: Int,
  method: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> Result(HeldConnection, String)

@external(erlang, "relay_http_ffi", "read_until")
fn read_until(
  connection: HeldConnection,
  needle: BitArray,
  timeout_ms: Int,
) -> Result(BitArray, String)

@external(erlang, "relay_http_ffi", "abort_connection")
fn abort_connection(connection: HeldConnection) -> BitArray

@external(erlang, "relay_ffi", "stop_supervisor")
fn stop_supervisor(pid: process.Pid) -> Nil

@external(erlang, "erlang", "suspend_process")
fn suspend_process(pid: process.Pid) -> Bool

type HeldConnection

type SlowNotice {
  SlowStarted(process.Pid)
  SlowFinished
}

type ProgressNotice {
  ProgressBurstStarted(process.Pid)
  ProgressBurstFinished
}

// --- shared helpers -----------------------------------------------------------

fn envelope(
  method: String,
  with_id: Bool,
  params: List(#(String, json.Json)),
) -> BitArray {
  envelope_with_protocol(method, with_id, params, "2026-07-28")
}

fn envelope_with_protocol(
  method: String,
  with_id: Bool,
  params: List(#(String, json.Json)),
  protocol_version: String,
) -> BitArray {
  envelope_with_meta(method, with_id, params, protocol_version, [])
}

fn envelope_with_meta(
  method: String,
  with_id: Bool,
  params: List(#(String, json.Json)),
  protocol_version: String,
  extra_meta: List(#(String, json.Json)),
) -> BitArray {
  let metadata =
    json.object([
      #(
        "io.modelcontextprotocol/protocolVersion",
        json.string(protocol_version),
      ),
      #("io.modelcontextprotocol/clientCapabilities", json.object([])),
      ..extra_meta
    ])
  let request_fields = [
    #("jsonrpc", json.string("2.0")),
    #("method", json.string(method)),
    #("params", json.object([#("_meta", metadata), ..params])),
  ]
  let request_fields = case with_id {
    True -> list.append(request_fields, [#("id", json.int(7))])
    False -> request_fields
  }
  json.object(request_fields)
  |> json.to_string()
  |> bit_array.from_string()
}

fn headers_with_protocol(
  method: String,
  accept: String,
  protocol_version: String,
) -> List(#(String, String)) {
  [
    #("Accept", accept),
    #("MCP-Protocol-Version", protocol_version),
    #("Mcp-Method", method),
  ]
}

fn headers(method: String, accept: String) -> List(#(String, String)) {
  [
    #("Accept", accept),
    #("mCp-pRoToCoL-vErSiOn", "2026-07-28"),
    #("McP-MeThOd", method),
  ]
}

fn headers_with_name(
  method: String,
  name: String,
  accept: String,
) -> List(#(String, String)) {
  [#("Mcp-Name", name), ..headers(method, accept)]
}

fn text(bytes: BitArray) -> String {
  bit_array.to_string(bytes) |> result.unwrap("")
}

fn no_input() -> codec.Codec(Nil) {
  codec.success(Nil)
}

fn text_input() -> codec.Codec(String) {
  use text <- codec.field("text", codec.string(), get: fn(text) { text })
  codec.success(text)
}

fn echo_definition() -> tool.Definition(String, String) {
  tool.define("echo", text_input(), codec.string())
}

fn echo_tool() -> tool.Tool(context) {
  tool.handle(echo_definition(), fn(text) { Ok(text) })
}

fn empty_server() -> server.Server(Nil) {
  server.new([])
}

fn echo_server() -> server.Server(Nil) {
  server.new([echo_tool()])
}

fn mounted(config: http.Config(context)) -> http.Handler(context) {
  let assert Ok(handler) = http.handler(config)
  handler
}

fn started(config: http.Config(context)) -> http.Handler(context) {
  let assert Ok(listener) = http.start(config)
  listener
}

fn connect(listener: http.Handler(context)) -> client.Client {
  connect_port(http.port(listener))
}

fn connect_port(port: Int) -> client.Client {
  let assert Ok(config) =
    client.http("http://127.0.0.1:" <> int.to_string(port) <> "/")
  let assert Ok(peer) = client.connect(config)
  peer
}

fn echo_call(text: String) -> request.Request(BitArray) {
  testing.request("tools/call", [
    #("name", json.string("echo")),
    #("arguments", json.object([#("text", json.string(text))])),
  ])
}

fn listen_params() -> List(#(String, json.Json)) {
  [#("notifications", json.object([#("toolsListChanged", json.bool(True))]))]
}

fn worker_exits_within(worker: process.Pid, attempts: Int) -> Bool {
  case process.is_alive(worker) {
    False -> True
    True ->
      case attempts <= 0 {
        True -> False
        False -> {
          process.sleep(10)
          worker_exits_within(worker, attempts - 1)
        }
      }
  }
}

fn index_of(haystack: String, needle: String) -> Int {
  case string.split_once(haystack, needle) {
    Ok(#(before, _)) -> string.length(before)
    Error(Nil) -> -1
  }
}

fn observe_rejections() -> #(
  process.Subject(telemetry.HttpRejectedMeta),
  sinal.Attachment,
) {
  let rejected = process.new_subject()
  let attachment =
    sinal.observe(telemetry.http_rejected_event(), fn(_, meta) {
      process.send(rejected, meta)
    })
  #(rejected, attachment)
}

fn receive_rejection(
  rejected: process.Subject(telemetry.HttpRejectedMeta),
  reason: telemetry.RejectReason,
) -> telemetry.HttpRejectedMeta {
  let assert Ok(meta) = process.receive(rejected, 1000)
  case meta.reason == reason {
    True -> meta
    False -> receive_rejection(rejected, reason)
  }
}

// --- the listener on the wire -------------------------------------------------

pub fn invalid_keepalive_rejected_before_listener_start_test() {
  http.new(empty_server())
  |> http.with_sse_keepalive(duration.milliseconds(0))
  |> http.start()
  |> should.equal(Error(http.InvalidConfig(http.SseKeepalive)))
}

pub fn streamable_http_loopback_test() {
  let listener =
    http.new(empty_server())
    |> http.with_max_body_bytes(512)
    |> http.with_max_response_bytes(4096)
    |> http.with_request_timeout(duration.seconds(2))
    |> http.with_allowed_hosts(["127.0.0.1"])
    |> http.with_allowed_origins(["http://127.0.0.1"])
    |> started
  let port = http.port(listener)
  let body = envelope("server/discover", True, [])
  let assert Ok(#(200, response_headers, response_body)) =
    local_request(
      port,
      "post",
      headers("server/discover", "application/json"),
      body,
    )
  should.be_true(string.contains(text(response_body), "supportedVersions"))
  should.equal(
    list.key_find(response_headers, "mcp-protocol-version"),
    Ok("2026-07-28"),
  )
  should.equal(
    list.key_find(response_headers, "content-type"),
    Ok("application/json"),
  )

  // A number outside the range of a float is a malformed body.
  let assert Ok(#(400, _, _)) =
    local_request(port, "post", headers("server/discover", "application/json"), <<
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"x\":1e400}":utf8,
    >>)

  // The routing headers must match the body.
  let assert Ok(#(400, _, _)) =
    local_request(port, "post", headers("tools/list", "application/json"), body)
  let assert Ok(#(400, _, mismatched_method_body)) =
    local_request(
      port,
      "post",
      headers("server/ping", "application/json"),
      body,
    )
  should.be_true(string.contains(text(mismatched_method_body), "-32020"))

  let unsupported_body =
    envelope_with_protocol("server/discover", True, [], "2099-01-01")
  let assert Ok(#(400, _, unsupported_response)) =
    local_request(
      port,
      "post",
      headers_with_protocol("server/discover", "application/json", "2099-01-01"),
      unsupported_body,
    )
  should.be_true(string.contains(text(unsupported_response), "-32022"))

  let version_mismatch_body =
    envelope_with_protocol("server/discover", True, [], "2025-11-25")
  let assert Ok(#(400, _, version_mismatch_response)) =
    local_request(
      port,
      "post",
      headers("server/discover", "application/json"),
      version_mismatch_body,
    )
  should.be_true(string.contains(text(version_mismatch_response), "-32020"))

  let unknown_method_body = envelope("testing/removed-method", True, [])
  let assert Ok(#(404, _, unknown_method_response)) =
    local_request(
      port,
      "post",
      headers("testing/removed-method", "application/json"),
      unknown_method_body,
    )
  should.be_true(string.contains(text(unknown_method_response), "-32601"))

  // resources/read and prompts/get need a matching Mcp-Name header.
  let resource_read =
    envelope("resources/read", True, [
      #("uri", json.string("memory://missing/1")),
    ])
  let assert Ok(#(400, _, _)) =
    local_request(
      port,
      "post",
      headers("resources/read", "application/json"),
      resource_read,
    )
  let assert Ok(#(400, _, _)) =
    local_request(
      port,
      "post",
      headers_with_name(
        "resources/read",
        "memory://different/1",
        "application/json",
      ),
      resource_read,
    )
  let assert Ok(#(200, _, missing_resource)) =
    local_request(
      port,
      "post",
      headers_with_name(
        "resources/read",
        "memory://missing/1",
        "application/json",
      ),
      resource_read,
    )
  should.be_true(string.contains(text(missing_resource), "-32602"))
  should.be_true(string.contains(
    text(missing_resource),
    "\"uri\":\"memory://missing/1\"",
  ))
  let prompt_get =
    envelope("prompts/get", True, [
      #("name", json.string("missing")),
      #("arguments", json.object([])),
    ])
  let assert Ok(#(400, _, _)) =
    local_request(
      port,
      "post",
      headers("prompts/get", "application/json"),
      prompt_get,
    )
  let assert Ok(#(200, _, missing_prompt)) =
    local_request(
      port,
      "post",
      headers_with_name("prompts/get", "missing", "application/json"),
      prompt_get,
    )
  should.be_true(string.contains(text(missing_prompt), "\"error\""))

  // Origin and Host allow-lists.
  let assert Ok(#(403, _, _)) =
    local_request(
      port,
      "post",
      [
        #("Origin", "http://attacker.invalid"),
        ..headers("server/discover", "application/json")
      ],
      body,
    )
  let assert Ok(#(403, _, _)) =
    local_request(
      port,
      "post",
      [
        #("Host", "rebound.invalid"),
        ..headers("server/discover", "application/json")
      ],
      body,
    )
  let assert Ok(#(405, put_headers, _)) =
    local_request(
      port,
      "put",
      headers("server/discover", "application/json"),
      body,
    )
  should.equal(list.key_find(put_headers, "allow"), Ok("POST"))
  let assert Ok(#(406, _, _)) =
    local_request(
      port,
      "post",
      headers("server/discover", "application/json;q=0, text/event-stream;q=0"),
      body,
    )

  // An immediate answer is JSON even when the client accepts SSE.
  let assert Ok(#(200, sse_headers, sse_body)) =
    local_request(
      port,
      "post",
      headers("server/discover", "text/event-stream"),
      body,
    )
  should.equal(
    list.key_find(sse_headers, "content-type"),
    Ok("application/json"),
  )
  should.be_true(string.contains(text(sse_body), "supportedVersions"))

  let oversized =
    json.string(string.repeat("x", 600))
    |> json.to_string
    |> bit_array.from_string
  let assert Ok(#(413, _, _)) =
    local_request(
      port,
      "post",
      headers("server/discover", "application/json"),
      oversized,
    )
  let notification =
    envelope("notifications/cancelled", False, [#("requestId", json.int(8))])
  let assert Ok(#(202, _, empty_body)) =
    local_request(
      port,
      "post",
      headers("notifications/cancelled", "application/json"),
      notification,
    )
  should.equal(bit_array.byte_size(empty_body), 0)
  http.stop(listener)
}

pub fn response_over_the_limit_is_not_sent_test() {
  let listener =
    http.new(empty_server())
    |> http.with_max_response_bytes(1)
    |> started
  let assert Ok(#(status, _, capped_body)) =
    local_request(
      http.port(listener),
      "post",
      headers("server/discover", "application/json, text/event-stream"),
      envelope("server/discover", True, []),
    )
  should.not_equal(status, 200)
  string.contains(text(capped_body), "supportedVersions") |> should.be_false
  http.stop(listener)
}

/// A progress notification is not a response: a buffered call whose result
/// exceeds the limit answers 504, whether or not it reported progress first.
pub fn buffered_overflow_after_progress_is_not_a_success_test() {
  let oversized =
    tool.define("oversized", no_input(), codec.string())
    |> tool.handle_call(fn(call, _input) {
      tool.report_progress(call, 1.0, None, None)
      // The endpoint reads the progress before the result is refused.
      process.sleep(50)
      Ok(tool.complete(string.repeat("x", 5000)))
    })
  let handler =
    mounted(
      http.new(server.new([oversized])) |> http.with_max_response_bytes(1000),
    )
  let request =
    testing.request("tools/call", [#("name", json.string("oversized"))])
    |> request.set_body(progress_call_envelope("oversized"))

  let response = http.handle(handler, request)

  testing.body_text(response)
  |> should.equal("Relay response timed out or exceeded its limit")
  response.status |> should.equal(504)
}

/// The same holds when the output ends before the endpoint first reads it,
/// with or without a notification in it.
pub fn buffered_overflow_before_the_first_read_is_not_a_success_test() {
  use reports_progress <- list.each([True, False])
  let oversized =
    tool.define("oversized", no_input(), codec.string())
    |> tool.handle_call(fn(call, _input) {
      case reports_progress {
        True -> tool.report_progress(call, 1.0, None, None)
        False -> Nil
      }
      Ok(tool.complete(string.repeat("x", 5000)))
    })
  let label = "first-read-" <> string.inspect(reports_progress)
  let handler =
    // The process that builds the context also reads the output. The runtime
    // runs the observer before it accepts the request, so the reader sleeps
    // until the output has ended.
    http.new_with_context(server.new([oversized]), fn(_) {
      let reader = process.self()
      let _ =
        sinal.observe(telemetry.request_admitted_event(), fn(_, meta) {
          case meta.listener == Some(label) {
            True -> suspend_for(reader, 100)
            False -> Nil
          }
        })
      Ok(Nil)
    })
    |> http.with_label(label)
    |> http.with_max_response_bytes(1000)
    |> mounted
  let request =
    testing.request("tools/call", [#("name", json.string("oversized"))])
    |> request.set_body(progress_call_envelope("oversized"))

  let response = http.handle(handler, request)

  testing.body_text(response)
  |> should.equal("Relay response timed out or exceeded its limit")
  response.status |> should.equal(504)
}

/// Returns once `pid` is suspended; it resumes when the helper exits.
fn suspend_for(pid: process.Pid, milliseconds: Int) -> Nil {
  let suspended = process.new_subject()
  process.spawn_unlinked(fn() {
    let _ = suspend_process(pid)
    process.send(suspended, Nil)
    process.sleep(milliseconds)
  })
  let assert Ok(Nil) = process.receive(suspended, 1000)
  Nil
}

pub fn live_sse_progress_burst_disconnect_cancels_worker_test() {
  let notices = process.new_subject()
  let listener =
    http.new_with_context(burst_progress_server(), fn(_) { Ok(notices) })
    // Long enough that only the disconnect, never the invocation timeout,
    // can end the worker within the wait below. The handler ignores the
    // cancellation, so it is killed when the short grace ends.
    |> http.with_request_timeout(duration.seconds(10))
    |> http.with_cancellation_grace(duration.milliseconds(100))
    |> started
  let assert Ok(200) =
    disconnect_after_first_sse_event(
      http.port(listener),
      "POST",
      [
        #("Accept", "application/json, text/event-stream"),
        #("MCP-Protocol-Version", "2026-07-28"),
        #("Mcp-Method", "tools/call"),
        #("Mcp-Name", "disconnect_probe"),
      ],
      progress_call_envelope("disconnect_probe"),
    )
  let assert Ok(ProgressBurstStarted(worker)) = process.receive(notices, 1000)
  should.be_true(worker_exits_within(worker, 100))
  case process.receive(notices, 0) {
    Ok(ProgressBurstFinished) -> should.fail()
    Ok(ProgressBurstStarted(_)) -> should.fail()
    Error(Nil) -> Nil
  }
  http.stop(listener)
}

/// Streamable HTTP cancels a request when its client disconnects. A buffered
/// JSON call writes nothing until it finishes, so the listener must notice the
/// closed socket itself, cancel the invocation, and write no result.
pub fn buffered_call_disconnect_cancels_worker_test() {
  let notices = process.new_subject()
  let cancelled = process.new_subject()
  let attachment =
    sinal.observe(telemetry.invocation_cancelled_event(), fn(_, meta) {
      process.send(cancelled, meta)
    })
  let listener =
    http.new_with_context(slow_server(), fn(_) { Ok(notices) })
    |> http.with_request_timeout(duration.seconds(5))
    // The handler ignores the cancellation: it is killed when the grace
    // ends, well before it would finish.
    |> http.with_cancellation_grace(duration.milliseconds(100))
    |> started
  let body =
    envelope("tools/call", True, [
      #("name", json.string("slow_probe")),
      #("arguments", json.object([])),
    ])
  let assert Ok(connection) =
    send_and_hold(
      http.port(listener),
      "POST",
      headers_with_name("tools/call", "slow_probe", "application/json"),
      body,
    )
  let assert Ok(SlowStarted(worker)) = process.receive(notices, 1000)
  // No response has been written while the call runs.
  let written = abort_connection(connection)
  let stopped = worker_exits_within(worker, 100)
  // Without cancellation the worker would outlive this test and emit
  // telemetry into later ones, so stop it before asserting.
  case stopped {
    True -> Nil
    False -> process.kill(worker)
  }
  let cancellation = process.receive(cancelled, 1000)
  let assert Ok(Nil) = sinal.detach(attachment)
  http.stop(listener)
  should.equal(written, <<>>)
  should.be_true(stopped)
  let assert Ok(meta) = cancellation
  meta.method |> should.equal("tools/call")
  meta.tool |> should.equal(Some("slow_probe"))
  // The handler never finished, so no result was produced for the call.
  should.equal(process.receive(notices, 300), Error(Nil))
}

type DownstreamNotice {
  DownstreamStarted(process.Pid)
  DownstreamCancelConfirmed
}

/// TH-3: a handler that started work elsewhere cancels it when its
/// `tool.cancelled` selector fires. After an HTTP disconnect it keeps the
/// cancellation grace, so the cancellation is confirmed before Relay could
/// kill the handler.
pub fn disconnect_gives_the_cancelled_handler_its_grace_test() {
  let notices = process.new_subject()
  let listener =
    http.new_with_context(downstream_server(), fn(_) { Ok(notices) })
    |> http.with_request_timeout(duration.seconds(10))
    |> started
  let body =
    envelope("tools/call", True, [
      #("name", json.string("downstream_probe")),
      #("arguments", json.object([])),
    ])
  let assert Ok(connection) =
    send_and_hold(
      http.port(listener),
      "POST",
      headers_with_name("tools/call", "downstream_probe", "application/json"),
      body,
    )
  let assert Ok(DownstreamStarted(worker)) = process.receive(notices, 1000)
  let monitor = process.monitor(worker)
  let written = abort_connection(connection)
  let confirmed = process.receive(notices, 2000)
  let exit =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down.reason })
    |> process.selector_receive(2000)
  http.stop(listener)
  should.equal(written, <<>>)
  confirmed |> should.equal(Ok(DownstreamCancelConfirmed))
  // The handler returned on its own; Relay did not kill it.
  exit |> should.equal(Ok(process.Normal))
}

fn downstream_server() -> server.Server(process.Subject(DownstreamNotice)) {
  let probe =
    tool.define("downstream_probe", no_input(), no_input())
    |> tool.handle_call(fn(call, _input) {
      let notices = tool.context(call)
      // The work started elsewhere: a process that takes 200 ms to stop
      // once asked, then confirms.
      let handshake = process.new_subject()
      let _ =
        process.spawn_unlinked(fn() {
          let inbox = process.new_subject()
          process.send(handshake, inbox)
          case process.receive(inbox, 10_000) {
            Ok(confirm) -> {
              process.sleep(200)
              process.send(confirm, Nil)
            }
            Error(Nil) -> Nil
          }
        })
      let assert Ok(downstream) = process.receive(handshake, 1000)
      process.send(notices, DownstreamStarted(process.self()))
      case process.selector_receive(tool.cancelled(call), 10_000) {
        Ok(Nil) -> {
          let confirm = process.new_subject()
          process.send(downstream, confirm)
          case process.receive(confirm, 2000) {
            Ok(Nil) -> process.send(notices, DownstreamCancelConfirmed)
            Error(Nil) -> Nil
          }
        }
        Error(Nil) -> Nil
      }
      Ok(tool.complete(Nil))
    })
  server.new([probe])
}

fn slow_server() -> server.Server(process.Subject(SlowNotice)) {
  let slow_tool =
    tool.define("slow_probe", no_input(), no_input())
    |> tool.handle_call(fn(call, _input) {
      let notices = tool.context(call)
      process.send(notices, SlowStarted(process.self()))
      process.sleep(2000)
      process.send(notices, SlowFinished)
      Ok(tool.complete(Nil))
    })
  server.new([slow_tool])
}

fn progress_call_envelope(name: String) -> BitArray {
  envelope_with_meta(
    "tools/call",
    True,
    [#("name", json.string(name)), #("arguments", json.object([]))],
    "2026-07-28",
    [#("progressToken", json.int(1))],
  )
}

fn burst_progress_server() -> server.Server(process.Subject(ProgressNotice)) {
  let burst =
    tool.define("disconnect_probe", no_input(), no_input())
    |> tool.handle_call(fn(call, _input) {
      let notices = tool.context(call)
      process.send(notices, ProgressBurstStarted(process.self()))
      report_progress_burst(call, notices, 1, 100_000)
      Ok(tool.complete(Nil))
    })
  server.new([burst])
}

fn report_progress_burst(
  call: tool.Call(context),
  notices: process.Subject(ProgressNotice),
  current: Int,
  last: Int,
) -> Nil {
  case current > last {
    True -> process.send(notices, ProgressBurstFinished)
    False -> {
      tool.report_progress(call, int.to_float(current), None, None)
      report_progress_burst(call, notices, current + 1, last)
    }
  }
}

// --- server-sent events -------------------------------------------------------

pub fn progress_streams_events_before_the_result_test() {
  let progress =
    tool.define("progress", no_input(), no_input())
    |> tool.handle_call(fn(call, _input) {
      tool.report_progress(call, 1.0, Some(2.0), Some("half way"))
      tool.report_progress(call, 2.0, Some(2.0), None)
      process.sleep(50)
      Ok(tool.complete(Nil))
    })
  let listener = started(http.new(server.new([progress])))
  let assert Ok(#(200, response_headers, body)) =
    local_request(
      http.port(listener),
      "post",
      headers_with_name(
        "tools/call",
        "progress",
        "application/json, text/event-stream",
      ),
      progress_call_envelope("progress"),
    )
  http.stop(listener)
  list.key_find(response_headers, "content-type")
  |> should.equal(Ok("text/event-stream"))
  list.key_find(response_headers, "transfer-encoding")
  |> should.equal(Ok("chunked"))
  list.key_find(response_headers, "connection") |> should.equal(Ok("close"))
  let body = text(body)
  let events =
    string.split(body, "\n\n")
    |> list.filter(fn(event) { event != "" })
  list.length(events) |> should.equal(3)
  list.all(events, string.starts_with(_, "data: ")) |> should.be_true
  let assert [first, second, last] = events
  string.contains(first, "notifications/progress") |> should.be_true
  string.contains(first, "half way") |> should.be_true
  string.contains(second, "notifications/progress") |> should.be_true
  string.contains(last, "\"result\"") |> should.be_true
  { index_of(body, "notifications/progress") < index_of(body, "\"result\"") }
  |> should.be_true
}

pub fn idle_listen_stream_writes_keepalive_comments_test() {
  let listener =
    http.new(echo_server())
    |> http.with_sse_keepalive(duration.milliseconds(30))
    |> started
  let assert Ok(connection) =
    send_and_hold(
      http.port(listener),
      "POST",
      headers("subscriptions/listen", "text/event-stream"),
      envelope("subscriptions/listen", True, listen_params()),
    )
  let assert Ok(head) =
    read_until(connection, <<"notifications/subscriptions/acknowledged">>, 2000)
  string.contains(text(head), "text/event-stream") |> should.be_true
  let assert Ok(_) = read_until(connection, <<": keepalive\n\n">>, 1000)
  let assert Ok(_) = read_until(connection, <<": keepalive\n\n">>, 1000)
  let _ = abort_connection(connection)
  http.stop(listener)
}

// --- the mountable handler ----------------------------------------------------

pub fn mounted_handler_answers_mcp_requests_test() {
  let handler = mounted(http.new(echo_server()))

  let call = http.handle(handler, echo_call("hello"))
  call.status |> should.equal(200)
  response.get_header(call, "content-type")
  |> should.equal(Ok("application/json"))
  response.get_header(call, "mcp-protocol-version")
  |> should.equal(Ok("2026-07-28"))
  let body = testing.body_text(call)
  string.contains(body, "\"result\"") |> should.be_true
  string.contains(body, "hello") |> should.be_true

  let listing = http.handle(handler, testing.request("tools/list", []))
  listing.status |> should.equal(200)
  string.contains(testing.body_text(listing), "\"echo\"") |> should.be_true

  let notification =
    http.handle(
      handler,
      testing.request("notifications/cancelled", [
        #("requestId", json.string("unknown")),
      ]),
    )
  notification.status |> should.equal(202)
  testing.body_text(notification) |> should.equal("")
}

pub fn mounted_handler_refuses_bad_requests_test() {
  let handler =
    mounted(http.new(echo_server()) |> http.with_max_body_bytes(256))

  let get =
    http.handle(handler, echo_call("x") |> request.set_method(gleam_http.Get))
  get.status |> should.equal(405)
  response.get_header(get, "allow") |> should.equal(Ok("POST"))

  let wrong_type =
    http.handle(
      handler,
      echo_call("x") |> request.set_header("content-type", "text/plain"),
    )
  wrong_type.status |> should.equal(415)

  let wrong_accept =
    http.handle(
      handler,
      echo_call("x") |> request.set_header("accept", "text/html"),
    )
  wrong_accept.status |> should.equal(406)

  let wrong_host =
    http.handle(handler, echo_call("x") |> request.set_host("evil.example"))
  wrong_host.status |> should.equal(403)

  let too_large = http.handle(handler, echo_call(string.repeat("x", 300)))
  too_large.status |> should.equal(413)

  let mismatch =
    http.handle(
      handler,
      echo_call("x") |> request.set_header("mcp-name", "another"),
    )
  mismatch.status |> should.equal(400)
  string.contains(testing.body_text(mismatch), "-32020") |> should.be_true

  // handle cannot stream, so it refuses subscriptions/listen.
  let listen =
    http.handle(
      handler,
      testing.request("subscriptions/listen", listen_params()),
    )
  listen.status |> should.equal(406)
}

pub fn host_must_be_an_authority_test() {
  let handler = mounted(http.new(echo_server()))
  let status = fn(host) {
    http.handle(handler, echo_call("x") |> request.set_host(host)).status
  }
  status("[::1]") |> should.equal(200)
  status("[::1]:8080") |> should.equal(200)
  status("[::1].evil.example") |> should.equal(403)
  status("[::1]junk") |> should.equal(403)
  status("[::1]:80.evil.example") |> should.equal(403)
  status("[::1") |> should.equal(403)
  status("[::1]:-1") |> should.equal(403)
  status("[::1]:99999") |> should.equal(403)
  status("[localhost]") |> should.equal(403)
  status("localhost:+80") |> should.equal(403)
}

// Mist cuts the host at its first colon, so the endpoint reads the header.
pub fn listener_checks_the_whole_host_header_test() {
  let listener = http.new(empty_server()) |> started
  let status = host_status(listener, local_request, _)
  status("localhost") |> should.equal(200)
  status("127.0.0.1:" <> int.to_string(http.port(listener)))
  |> should.equal(200)
  status("LocalHost:1") |> should.equal(200)
  status("[::1]:8080") |> should.equal(200)
  status("localhost:80.evil.example") |> should.equal(403)
  status("localhost:99999") |> should.equal(403)
  status("localhost:-1") |> should.equal(403)
  status("[::1].evil.example") |> should.equal(403)
  status("evil.example") |> should.equal(403)
  http.stop(listener)
}

pub fn ipv6_listener_answers_to_its_own_address_test() {
  let listener = http.new(empty_server()) |> http.with_bind("::1", 0) |> started
  let own = "[::1]:" <> int.to_string(http.port(listener))
  host_status(listener, local_ipv6_request, own) |> should.equal(200)
  http.stop(listener)
}

pub fn more_than_one_host_header_is_refused_test() {
  let handler = mounted(http.new(echo_server()))
  let call =
    echo_call("x")
    |> request.set_header("host", "localhost")
  http.handle(handler, call).status |> should.equal(200)
  let repeated = request.prepend_header(call, "host", "localhost")
  http.handle(handler, repeated).status |> should.equal(403)
}

fn host_status(
  listener: http.Handler(context),
  send: fn(Int, String, List(#(String, String)), BitArray) ->
    Result(#(Int, List(#(String, String)), BitArray), String),
  host: String,
) -> Int {
  let assert Ok(#(status, _, _)) =
    send(
      http.port(listener),
      "post",
      [#("Host", host), ..headers("server/discover", "application/json")],
      envelope("server/discover", True, []),
    )
  status
}

fn origin_status(handler: http.Handler(Nil), origin: String) -> Int {
  http.handle(handler, echo_call("x") |> request.set_header("origin", origin)).status
}

pub fn default_origins_require_the_listed_port_test() {
  let handler = mounted(http.new(echo_server()))

  // A default entry names no port, so it admits only the scheme default.
  origin_status(handler, "http://localhost") |> should.equal(200)
  origin_status(handler, "http://localhost:80") |> should.equal(200)
  origin_status(handler, "HTTP://LocalHost") |> should.equal(200)
  origin_status(handler, "http://127.0.0.1") |> should.equal(200)
  origin_status(handler, "http://[::1]") |> should.equal(200)
  origin_status(handler, "http://[::1]:80") |> should.equal(200)

  // Another local server's page is a different origin.
  origin_status(handler, "http://localhost:3000") |> should.equal(403)
  origin_status(handler, "http://127.0.0.1:5173") |> should.equal(403)
  origin_status(handler, "http://[::1]:8080") |> should.equal(403)
  origin_status(handler, "https://localhost") |> should.equal(403)
  origin_status(handler, "http://localhost:443") |> should.equal(403)
  origin_status(handler, "http://[localhost]") |> should.equal(403)
  origin_status(handler, "http://localhost:+80") |> should.equal(403)
}

pub fn default_origins_admit_the_listener_own_origin_test() {
  let listener = http.new(empty_server()) |> started
  let port = http.port(listener)
  let body = envelope("server/discover", True, [])
  let status = fn(origin) {
    let assert Ok(#(status, _, _)) =
      local_request(
        port,
        "post",
        [#("Origin", origin), ..headers("server/discover", "application/json")],
        body,
      )
    status
  }
  let own = ":" <> int.to_string(port)
  status("http://127.0.0.1" <> own) |> should.equal(200)
  status("http://localhost" <> own) |> should.equal(200)
  status("http://127.0.0.1") |> should.equal(200)
  status("http://127.0.0.1:" <> int.to_string(port + 1)) |> should.equal(403)
  status("https://127.0.0.1" <> own) |> should.equal(403)
  http.stop(listener)
}

pub fn more_than_one_origin_header_is_refused_test() {
  let handler = mounted(http.new(echo_server()))
  let with_origins = fn(first, second) {
    echo_call("x")
    |> request.prepend_header("origin", second)
    |> request.prepend_header("origin", first)
  }
  http.handle(
    handler,
    with_origins("http://attacker.invalid", "http://localhost"),
  ).status
  |> should.equal(403)
  http.handle(
    handler,
    with_origins("http://localhost", "http://attacker.invalid"),
  ).status
  |> should.equal(403)
  http.handle(handler, with_origins("http://localhost", "http://localhost")).status
  |> should.equal(403)
}

// Mist 6.0.3 keeps only the last of repeated headers, so a relay listener
// sees one Origin and cannot refuse duplicates. This pins that limitation;
// if mist starts preserving repeated headers, both requests become 403.
pub fn listener_sees_only_the_last_repeated_origin_test() {
  let listener = http.new(empty_server()) |> started
  let port = http.port(listener)
  let body = envelope("server/discover", True, [])
  let status = fn(first, second) {
    let assert Ok(#(status, _, _)) =
      local_request(
        port,
        "post",
        [
          #("Origin", first),
          #("Origin", second),
          ..headers("server/discover", "application/json")
        ],
        body,
      )
    status
  }
  status("http://attacker.invalid", "http://localhost") |> should.equal(200)
  status("http://localhost", "http://attacker.invalid") |> should.equal(403)
  http.stop(listener)
}

pub fn configured_origins_match_scheme_host_and_port_test() {
  let handler =
    mounted(
      http.new(echo_server())
      |> http.with_allowed_origins([
        "https://app.example.com",
        "http://localhost:3000",
      ]),
    )

  origin_status(handler, "https://app.example.com") |> should.equal(200)
  origin_status(handler, "https://app.example.com:443") |> should.equal(200)
  origin_status(handler, "https://APP.example.com") |> should.equal(200)
  origin_status(handler, "http://localhost:3000") |> should.equal(200)

  origin_status(handler, "https://app.example.com:8443") |> should.equal(403)
  origin_status(handler, "http://app.example.com") |> should.equal(403)
  origin_status(handler, "http://localhost") |> should.equal(403)
  origin_status(handler, "http://localhost:3001") |> should.equal(403)
  origin_status(handler, "http://localhost:3000/path") |> should.equal(403)
  origin_status(handler, "null") |> should.equal(403)
}

fn nested(depth: Int) -> json.Json {
  case depth {
    0 -> json.int(1)
    _ -> json.preprocessed_array([nested(depth - 1)])
  }
}

pub fn mounted_handler_refuses_deep_json_test() {
  let handler = mounted(http.new(echo_server()))
  let deep =
    testing.request("tools/call", [
      #("name", json.string("echo")),
      #("arguments", json.object([#("text", nested(70))])),
    ])
  let response = http.handle(handler, deep)
  response.status |> should.equal(400)
  string.contains(testing.body_text(response), "-32600") |> should.be_true

  // Within the depth limit, the same shape reaches the tool's input codec,
  // which refuses the object where `text` expects a string.
  let shallow =
    testing.request("tools/call", [
      #("name", json.string("echo")),
      #("arguments", json.object([#("text", nested(10))])),
    ])
  let response = http.handle(handler, shallow)
  response.status |> should.equal(200)
  let body = testing.body_text(response)
  string.contains(body, "\"isError\":true") |> should.be_true
  string.contains(body, "Invalid arguments: $[\\\"text\\\"]: expected a string")
  |> should.be_true
}

pub fn an_input_codec_message_reaches_telemetry_not_the_client_test() {
  // The application's own check writes the value it refused into its
  // message, which must not be published.
  let pin = {
    use pin <- codec.field(
      "pin",
      codec.string()
        |> codec.try_map(
          decode: fn(pin) {
            case string.length(pin) == 4 {
              True -> Ok(pin)
              False -> Error("pin " <> pin <> " is not four digits")
            }
          },
          encode: Ok,
          placeholder: "0000",
        ),
      get: fn(pin) { pin },
    )
    codec.success(pin)
  }
  let unlock = tool.handle(tool.define("unlock", pin, codec.string()), Ok)
  let handler = mounted(http.new(server.new([unlock])))
  let rejected = process.new_subject()
  let attachment =
    sinal.observe(telemetry.arguments_rejected_event(), fn(_, meta) {
      process.send(rejected, meta)
    })

  let response =
    http.handle(
      handler,
      testing.request("tools/call", [
        #("name", json.string("unlock")),
        #("arguments", json.object([#("pin", json.string("918273"))])),
      ]),
    )
  response.status |> should.equal(200)
  let body = testing.body_text(response)
  string.contains(body, "\"isError\":true") |> should.be_true
  string.contains(
    body,
    "Invalid arguments: $[\\\"pin\\\"]: custom validation failed",
  )
  |> should.be_true
  string.contains(body, "918273") |> should.be_false
  string.contains(body, "four digits") |> should.be_false

  // The server's own observers get the codec's message.
  let assert Ok(meta) = process.receive(rejected, 1000)
  meta.tool |> should.equal("unlock")
  meta.path |> should.equal("$[\"pin\"]")
  meta.detail |> should.equal("$[\"pin\"]: pin 918273 is not four digits")
  sinal.detach(attachment)
}

pub fn invalid_arguments_are_a_tool_error_with_detail_test() {
  let handler = mounted(http.new(echo_server()))
  // `text` must be a string; the value sent is a number the reply must not
  // repeat.
  let wrong_type =
    testing.request("tools/call", [
      #("name", json.string("echo")),
      #("arguments", json.object([#("text", json.int(918_273))])),
    ])
  let response = http.handle(handler, wrong_type)
  response.status |> should.equal(200)
  let body = testing.body_text(response)
  string.contains(body, "\"isError\":true") |> should.be_true
  string.contains(body, "$[\\\"text\\\"]: expected a string")
  |> should.be_true
  string.contains(body, "918273") |> should.be_false

  // A missing field names the field.
  let missing =
    testing.request("tools/call", [
      #("name", json.string("echo")),
      #("arguments", json.object([])),
    ])
  let body = testing.body_text(http.handle(handler, missing))
  string.contains(body, "\"isError\":true") |> should.be_true
  string.contains(body, "$[\\\"text\\\"]: missing field") |> should.be_true
}

pub fn depth_is_checked_before_the_body_is_parsed_test() {
  let handler = mounted(http.new(echo_server()))
  // Deeper than the limit and not valid JSON: the depth scan refuses it
  // before any parse is attempted.
  let deep_and_broken =
    testing.request("tools/call", [])
    |> request.set_body(bit_array.from_string(string.repeat("[", 70)))
  let response = http.handle(handler, deep_and_broken)
  response.status |> should.equal(400)
  string.contains(testing.body_text(response), "nesting") |> should.be_true
}

pub fn context_builder_sees_the_request_test() {
  let invoked = process.new_subject()
  let whoami =
    tool.define("whoami", no_input(), codec.string())
    |> tool.handle_call(fn(call, _input) {
      process.send(invoked, Nil)
      Ok(tool.complete("tenant " <> tool.context(call)))
    })
  let handler =
    http.new_with_context(server.new([whoami]), fn(request) {
      case request.get_header(request, "x-tenant") {
        Ok(tenant) -> Ok(tenant)
        Error(Nil) ->
          Error(
            response.new(418)
            |> response.set_header("x-refused", "no-tenant")
            |> response.set_body(bytes_tree.from_string("no tenant")),
          )
      }
    })
    |> mounted
  let call =
    testing.request("tools/call", [
      #("name", json.string("whoami")),
      #("arguments", json.object([])),
    ])

  let answered =
    http.handle(handler, request.set_header(call, "x-tenant", "acme"))
  answered.status |> should.equal(200)
  string.contains(testing.body_text(answered), "tenant acme") |> should.be_true
  process.receive(invoked, 1000) |> should.equal(Ok(Nil))

  // The builder's response is returned as is and the server never runs.
  let refused = http.handle(handler, call)
  refused.status |> should.equal(418)
  response.get_header(refused, "x-refused") |> should.equal(Ok("no-tenant"))
  testing.body_text(refused) |> should.equal("no tenant")
  process.receive(invoked, 100) |> should.equal(Error(Nil))
}

// --- request and stream caps --------------------------------------------------

fn gated_tool(
  entered: process.Subject(process.Subject(Nil)),
) -> tool.Tool(context) {
  tool.define("gated", no_input(), no_input())
  |> tool.handle_call(fn(call, _input) {
    let release = process.new_subject()
    process.send(entered, release)
    let _ =
      process.new_selector()
      |> process.select(release)
      |> process.merge_selector(tool.cancelled(call))
      |> process.selector_receive(5000)
    Ok(tool.complete(Nil))
  })
}

pub fn requests_beyond_the_concurrency_cap_get_503_test() {
  let entered = process.new_subject()
  let handler =
    http.new(server.new([gated_tool(entered)]))
    |> http.with_max_concurrent_requests(1)
    |> mounted
  let #(rejected, attachment) = observe_rejections()
  let results = process.new_subject()
  let gated =
    testing.request("tools/call", [
      #("name", json.string("gated")),
      #("arguments", json.object([])),
    ])
  process.spawn(fn() { process.send(results, http.handle(handler, gated)) })
  let assert Ok(release) = process.receive(entered, 1000)

  let busy = http.handle(handler, testing.request("tools/list", []))
  busy.status |> should.equal(503)
  response.get_header(busy, "retry-after") |> should.equal(Ok("1"))
  let meta = receive_rejection(rejected, telemetry.TooManyRequests)
  meta.status |> should.equal(503)
  let assert Ok(Nil) = sinal.detach(attachment)

  // The slot is released when the first request ends.
  process.send(release, Nil)
  let assert Ok(first) = process.receive(results, 2000)
  first.status |> should.equal(200)
  let later = http.handle(handler, testing.request("tools/list", []))
  later.status |> should.equal(200)
}

fn caller_endpoint(
  entered: process.Subject(process.Subject(Nil)),
) -> http.Config(String) {
  http.new_with_context(server.new([gated_tool(entered)]), fn(request) {
    Ok(result.unwrap(request.get_header(request, "x-caller"), "anonymous"))
  })
}

fn as_caller(
  request: request.Request(BitArray),
  caller: String,
) -> request.Request(BitArray) {
  request.set_header(request, "x-caller", caller)
}

fn gated_call() -> request.Request(BitArray) {
  testing.request("tools/call", [
    #("name", json.string("gated")),
    #("arguments", json.object([])),
  ])
}

fn list_call() -> request.Request(BitArray) {
  testing.request("tools/list", [])
}

fn hold_call(
  handler: http.Handler(String),
  caller: String,
  entered: process.Subject(process.Subject(Nil)),
) -> #(
  process.Pid,
  process.Subject(response.Response(bytes_tree.BytesTree)),
  process.Subject(Nil),
) {
  let results = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      process.send(
        results,
        http.handle(handler, as_caller(gated_call(), caller)),
      )
    })
  let assert Ok(release) = process.receive(entered, 1000)
  #(pid, results, release)
}

pub fn a_caller_at_its_limit_gets_429_while_another_is_served_test() {
  let entered = process.new_subject()
  let handler =
    caller_endpoint(entered)
    |> http.with_max_concurrent_requests(2)
    |> http.with_max_concurrent_requests_per(1, fn(caller) { caller })
    |> mounted
  let #(rejected, attachment) = observe_rejections()
  let #(_, results, release) = hold_call(handler, "a", entered)

  let busy = http.handle(handler, as_caller(list_call(), "a"))
  busy.status |> should.equal(429)
  response.get_header(busy, "retry-after") |> should.equal(Ok("1"))
  testing.body_text(busy)
  |> should.equal("Too many concurrent requests for this caller")
  let meta = receive_rejection(rejected, telemetry.CallerBusy)
  meta.status |> should.equal(429)
  let assert Ok(Nil) = sinal.detach(attachment)

  // The refusal returned its endpoint slot, and another caller is served.
  let other = http.handle(handler, as_caller(list_call(), "b"))
  other.status |> should.equal(200)

  // The caller's place frees when its request completes.
  process.send(release, Nil)
  let assert Ok(first) = process.receive(results, 2000)
  first.status |> should.equal(200)
  let later = http.handle(handler, as_caller(list_call(), "a"))
  later.status |> should.equal(200)
}

pub fn a_crashed_request_frees_its_callers_place_test() {
  let entered = process.new_subject()
  let handler =
    caller_endpoint(entered)
    |> http.with_max_concurrent_requests_per(1, fn(caller) { caller })
    |> http.with_cancellation_grace(duration.milliseconds(50))
    |> mounted
  let #(pid, _, _) = hold_call(handler, "a", entered)
  http.handle(handler, as_caller(list_call(), "a")).status
  |> should.equal(429)

  process.kill(pid)
  served_eventually(handler, "a", 250) |> should.be_true
}

fn served_eventually(
  handler: http.Handler(String),
  caller: String,
  attempts: Int,
) -> Bool {
  case http.handle(handler, as_caller(list_call(), caller)).status {
    200 -> True
    _ ->
      case attempts <= 0 {
        True -> False
        False -> {
          process.sleep(20)
          served_eventually(handler, caller, attempts - 1)
        }
      }
  }
}

pub fn without_a_per_caller_limit_one_caller_may_fill_the_endpoint_test() {
  let entered = process.new_subject()
  let handler =
    caller_endpoint(entered)
    |> http.with_max_concurrent_requests(2)
    |> mounted
  let #(_, _, first) = hold_call(handler, "a", entered)
  let #(_, _, second) = hold_call(handler, "a", entered)
  http.handle(handler, as_caller(list_call(), "a")).status
  |> should.equal(503)
  process.send(first, Nil)
  process.send(second, Nil)
}

pub fn the_endpoint_cap_answers_503_before_the_per_caller_limit_test() {
  let entered = process.new_subject()
  let handler =
    caller_endpoint(entered)
    |> http.with_max_concurrent_requests(1)
    |> http.with_max_concurrent_requests_per(1, fn(caller) { caller })
    |> mounted
  let #(_, _, release) = hold_call(handler, "a", entered)
  http.handle(handler, as_caller(list_call(), "a")).status
  |> should.equal(503)
  http.handle(handler, as_caller(list_call(), "b")).status
  |> should.equal(503)
  process.send(release, Nil)
}

fn connect_as(
  listener: http.Handler(context),
  caller: String,
) -> client.Client {
  let assert Ok(config) =
    client.http(
      "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/",
    )
  let assert Ok(peer) =
    config
    |> client.with_headers(fn() { [#("x-caller", caller)] })
    |> client.connect
  peer
}

pub fn a_caller_at_its_listen_stream_limit_gets_429_test() {
  let listener =
    http.new_with_context(server.new([echo_tool()]), fn(request) {
      Ok(result.unwrap(request.get_header(request, "x-caller"), "anonymous"))
    })
    |> http.with_max_concurrent_requests_per(1, fn(caller) { caller })
    |> http.with_max_listen_streams_per(1, fn(caller) { caller })
    |> http.with_sse_keepalive(duration.milliseconds(20))
    |> started
  let a = connect_as(listener, "a")
  let b = connect_as(listener, "b")
  let #(rejected, attachment) = observe_rejections()
  let assert Ok(first) = client.listen(a, [subscriptions.ToolsListChanged])

  let assert Error(client.HttpStatus(429, _)) =
    client.listen(a, [subscriptions.ToolsListChanged]) |> reason_support.of
  let meta = receive_rejection(rejected, telemetry.CallerBusy)
  meta.status |> should.equal(429)
  let assert Ok(Nil) = sinal.detach(attachment)

  // Another caller opens its own stream.
  let assert Ok(other) = client.listen(b, [subscriptions.ToolsListChanged])

  // An open stream takes no place from the caller's request limit.
  let assert Ok(client.Succeeded("still served", _)) =
    client.call(a, echo_definition(), "still served")

  // Closing the stream frees the caller's place once the next keepalive
  // fails, and the caller is admitted again.
  client.close_subscription(first)
  let assert Ok(again) = listen_eventually(a, 50)

  client.close_subscription(again)
  client.close_subscription(other)
  client.close(a)
  client.close(b)
  http.stop(listener)
}

fn listen_eventually(
  peer: client.Client,
  attempts: Int,
) -> Result(client.Subscription, client.Error) {
  case client.listen(peer, [subscriptions.ToolsListChanged]) {
    Ok(subscription) -> Ok(subscription)
    Error(error) ->
      case attempts <= 0 {
        True -> Error(error)
        False -> {
          process.sleep(20)
          listen_eventually(peer, attempts - 1)
        }
      }
  }
}

pub fn listen_streams_beyond_the_cap_get_503_test() {
  let listener =
    http.new(echo_server())
    |> http.with_max_listen_streams(1)
    |> http.with_sse_keepalive(duration.milliseconds(20))
    |> started
  let peer = connect(listener)
  let #(rejected, attachment) = observe_rejections()
  let assert Ok(first) = client.listen(peer, [subscriptions.ToolsListChanged])

  let assert Error(client.HttpStatus(503, _)) =
    client.listen(peer, [subscriptions.ToolsListChanged]) |> reason_support.of
  let meta = receive_rejection(rejected, telemetry.TooManyStreams)
  meta.status |> should.equal(503)
  let assert Ok(Nil) = sinal.detach(attachment)

  // Ordinary requests still run while the stream is open.
  let assert Ok(client.Succeeded("still served", _)) =
    client.call(peer, echo_definition(), "still served")

  // Closing the stream frees its slot once the next keepalive fails.
  client.close_subscription(first)
  let assert Ok(second) = listen_eventually(peer, 50)
  client.close_subscription(second)
  client.close(peer)
  http.stop(listener)
}

@external(erlang, "relay_ffi", "monotonic_time_ms")
fn monotonic_ms() -> Int

// Reads the stream until a notification or an error arrives, or until `until`
// passes. Keepalives end a single wait early with `Ok(None)`.
fn wait_for_notification(
  subscription: client.Subscription,
  until: Int,
) -> Result(Option(subscriptions.Notification), client.Error) {
  let left = until - monotonic_ms()
  case left <= 0 {
    True -> Ok(None)
    False ->
      case client.next_notification(subscription, duration.milliseconds(left)) {
        Ok(None) -> wait_for_notification(subscription, until)
        other -> other
      }
  }
}

// The request timeout bounds opening a stream, not the established stream:
// every HTTP call has a finite deadline, so a stream's is the listen timeout.
pub fn listen_streams_outlive_the_request_timeout_test() {
  let listener =
    http.new(echo_server())
    |> http.with_sse_keepalive(duration.milliseconds(50))
    |> started
  let assert Ok(config) =
    client.http(
      "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/",
    )
  let assert Ok(peer) =
    config
    |> client.with_timeout(duration.milliseconds(300))
    |> client.connect
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])

  wait_for_notification(subscription, monotonic_ms() + 1500)
  |> should.equal(Ok(None))
  http.notify(listener, subscriptions.ToolsListChanged)
  client.next_notification(subscription, duration.seconds(2))
  |> should.equal(Ok(Some(subscriptions.ToolsListChanged)))

  client.close_subscription(subscription)
  client.close(peer)
  http.stop(listener)
}

pub fn listen_streams_end_at_the_listen_timeout_test() {
  let listener =
    http.new(echo_server())
    |> http.with_sse_keepalive(duration.milliseconds(50))
    |> started
  let assert Ok(config) =
    client.http(
      "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/",
    )
  let assert Ok(peer) =
    config
    |> client.with_listen_timeout(duration.milliseconds(300))
    |> client.connect
  // The first request loads code, which must not cost the stream its time.
  let assert Ok(_) = client.discover(peer)
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])

  let assert Error(ended) =
    wait_for_notification(subscription, monotonic_ms() + 2000)
  let assert client.TimedOut(client.Completed) = client.reason(ended)
  // The server had confirmed the stream, so no part of it is in doubt.
  assert !client.is_retryable(ended, idempotent: True)

  client.close(peer)
  http.stop(listener)
}

pub fn listen_streams_end_by_their_views_limits_as_completed_test() {
  let listener = http.new(echo_server()) |> started
  let assert Ok(config) =
    client.http(
      "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/",
    )
  let assert Ok(peer) = client.connect(config)
  // The first request loads code, which must not cost the stream its time.
  let assert Ok(_) = client.discover(peer)
  let assert Ok(short) =
    client.with_deadline(peer, deadline.after(duration.milliseconds(300)))
    |> client.listen([subscriptions.ToolsListChanged])
  let assert Error(client.TimedOut(client.Completed)) =
    wait_for_notification(short, monotonic_ms() + 2000)
    |> reason_support.of

  use token <- cancellation.with_token
  let assert Ok(cancelled) =
    client.with_cancellation(peer, token)
    |> client.listen([subscriptions.ToolsListChanged])
  cancellation.cancel(token)
  let assert Error(client.Cancelled(client.Completed)) =
    wait_for_notification(cancelled, monotonic_ms() + 2000)
    |> reason_support.of
  client.close(peer)
  http.stop(listener)
}

pub fn listen_streams_of_a_closed_client_end_as_completed_test() {
  let listener = http.new(echo_server()) |> started
  let assert Ok(config) =
    client.http(
      "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/",
    )
  let assert Ok(peer) = client.connect(config)
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  client.close(peer)
  let assert Error(client.Cancelled(client.Completed)) =
    wait_for_notification(subscription, monotonic_ms() + 2000)
    |> reason_support.of
  http.stop(listener)
}

// The caller ended nothing here: its HTTP client went away under the stream.
pub fn a_listen_stream_whose_http_client_died_is_in_doubt_test() {
  let listener = http.new(echo_server()) |> started
  let guns = process.new_subject()
  // HTTP Gun is linked to the process that starts it, and dies with it.
  let holder =
    process.spawn_unlinked(fn() {
      let assert Ok(gun) =
        gun_config.default()
        |> gun_config.with_destination(
          destination.default() |> destination.allow_loopback,
        )
        |> http_gun.start
      process.send(guns, gun)
      process.sleep_forever()
    })
  let assert Ok(gun) = process.receive(guns, 2000)
  let assert Ok(config) =
    client.http(
      "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/",
    )
  let assert Ok(peer) = config |> client.with_http_client(gun) |> client.connect
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  process.kill(holder)
  let assert Error(client.Cancelled(client.MaybeSent)) =
    wait_for_notification(subscription, monotonic_ms() + 2000)
    |> reason_support.of
  http.stop(listener)
}

pub fn a_listen_stream_whose_connecting_process_died_is_in_doubt_test() {
  let listener = http.new(echo_server()) |> started
  let peers = process.new_subject()
  let connector =
    process.spawn_unlinked(fn() {
      process.send(peers, connect(listener))
      process.sleep_forever()
    })
  let assert Ok(peer) = process.receive(peers, 2000)
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  process.kill(connector)
  let assert Error(client.Cancelled(client.MaybeSent)) =
    wait_for_notification(subscription, monotonic_ms() + 2000)
    |> reason_support.of
  http.stop(listener)
}

// Silence is a sign of a lost server and not a limit of this stream, so a
// client that reconnects must still learn that it may.
pub fn a_silent_listen_stream_stays_retryable_test() {
  let listener =
    http.new(echo_server())
    |> http.with_sse_keepalive(duration.seconds(10))
    |> started
  let assert Ok(gun) =
    gun_config.default()
    |> gun_config.with_destination(
      destination.default() |> destination.allow_loopback,
    )
    |> gun_config.with_idle_timeout(
      gun_config.After(duration.milliseconds(300)),
    )
    |> http_gun.start
  let assert Ok(config) =
    client.http(
      "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/",
    )
  let assert Ok(peer) = config |> client.with_http_client(gun) |> client.connect
  // The first request loads code, which must not count as silence.
  let assert Ok(_) = client.discover(peer)
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let assert Error(lost) =
    wait_for_notification(subscription, monotonic_ms() + 2000)
  let assert client.TimedOut(client.MaybeSent) = client.reason(lost)
  assert client.is_retryable(lost, idempotent: True)
  client.close(peer)
  http_gun.stop(gun)
  http.stop(listener)
}

pub fn ordinary_calls_follow_the_request_timeout_not_the_listen_timeout_test() {
  let pause =
    tool.handle(tool.define("pause", no_input(), codec.string()), fn(_) {
      process.sleep(800)
      Ok("done")
    })
  let listener = http.new(server.new([pause])) |> started
  let assert Ok(config) =
    client.http(
      "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/",
    )
  let assert Ok(peer) =
    config
    |> client.with_timeout(duration.seconds(5))
    |> client.with_listen_timeout(duration.milliseconds(300))
    |> client.connect

  // The call takes longer than the listen timeout and well within the
  // request timeout, which is the only bound an ordinary call has.
  let assert Ok(client.Succeeded("done", _)) =
    client.call(peer, tool.define("pause", no_input(), codec.string()), Nil)

  client.close(peer)
  http.stop(listener)
}

pub fn listen_timeout_must_be_positive_test() {
  let assert Ok(config) = client.http("http://127.0.0.1:1/")
  let assert Error(error) =
    config
    |> client.with_listen_timeout(duration.milliseconds(0))
    |> client.connect
  client.describe_error(error)
  |> string.contains("the listen timeout")
  |> should.be_true
}

// --- mounting in an application's mist server ---------------------------------

pub fn mist_handler_serves_mcp_with_streaming_test() {
  let readme =
    resources.static("memo://readme", "Readme", fn(_context, uri) {
      Ok([content.text_resource(uri, "Hello")])
    })
  let handler =
    http.new(echo_server() |> server.with_resources([readme])) |> mounted
  let ports = process.new_subject()
  let assert Ok(application) =
    mist.new(http.mist_handler(handler))
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _scheme, _interface) {
      process.send(ports, port)
    })
    |> mist.start
  let assert Ok(port) = process.receive(ports, 2000)
  let peer = connect_port(port)

  let assert Ok(discovery) = client.discover(peer)
  discovery.supported_versions |> list.contains("2026-07-28") |> should.be_true
  let assert Ok(client.Succeeded("mounted", _)) =
    client.call(peer, echo_definition(), "mounted")

  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ResourceUpdated("memo://readme")])
  http.notify(handler, subscriptions.ResourceUpdated("memo://readme"))
  client.next_notification(subscription, duration.seconds(2))
  |> should.equal(Ok(Some(subscriptions.ResourceUpdated("memo://readme"))))
  client.close_subscription(subscription)
  client.close(peer)
  process.unlink(application.pid)
  stop_supervisor(application.pid)
  http.stop(handler)
}

// --- dynamic registration -----------------------------------------------------

fn tool_names(peer: client.Client) -> List(String) {
  let assert Ok(declarations) = client.list_tools(peer)
  list.map(declarations, fn(declaration) { declaration.name })
}

pub fn registration_changes_listings_and_notifies_streams_test() {
  let readme =
    resources.static("memo://readme", "Readme", fn(_context, uri) {
      Ok([content.text_resource(uri, "Hello")])
    })
  let listener =
    http.new(echo_server() |> server.with_resources([readme])) |> started
  let peer = connect(listener)
  let assert Ok(subscription) =
    client.listen(peer, [
      subscriptions.ToolsListChanged,
      subscriptions.ResourceUpdated("memo://readme"),
    ])
  let extra =
    tool.define("extra", no_input(), no_input())
    |> tool.handle(fn(_) { Ok(Nil) })

  http.register_tool(listener, extra) |> should.equal(Ok(Nil))
  http.register_tool(listener, extra)
  |> should.equal(Error(server.DuplicateTool("extra")))
  client.next_notification(subscription, duration.seconds(2))
  |> should.equal(Ok(Some(subscriptions.ToolsListChanged)))
  tool_names(peer) |> should.equal(["echo", "extra"])

  http.unregister_tool(listener, "extra") |> should.be_true
  http.unregister_tool(listener, "extra") |> should.be_false
  client.next_notification(subscription, duration.seconds(2))
  |> should.equal(Ok(Some(subscriptions.ToolsListChanged)))
  tool_names(peer) |> should.equal(["echo"])

  http.notify(listener, subscriptions.ResourceUpdated("memo://readme"))
  client.next_notification(subscription, duration.seconds(2))
  |> should.equal(Ok(Some(subscriptions.ResourceUpdated("memo://readme"))))
  client.next_notification(subscription, duration.milliseconds(50))
  |> should.equal(Ok(None))

  client.close_subscription(subscription)
  client.close(peer)
  http.stop(listener)
}

pub fn mounted_handler_sees_registered_tools_test() {
  let handler = mounted(http.new(empty_server()))
  let assert Ok(Nil) = http.register_tool(handler, echo_tool())
  let call = http.handle(handler, echo_call("registered"))
  string.contains(testing.body_text(call), "registered") |> should.be_true
  http.unregister_tool(handler, "echo") |> should.be_true
  let gone = http.handle(handler, echo_call("registered"))
  string.contains(testing.body_text(gone), "-32602") |> should.be_true
}

// --- correlation and request ids across the wire -------------------------------

type Seen {
  Seen(
    correlation: correlation.Correlation,
    request_id: tool.RequestId,
    idempotency_key: option.Option(String),
  )
}

fn seen_tool(seen: process.Subject(Seen)) -> tool.Tool(context) {
  tool.define("whoami", no_input(), codec.string())
  |> tool.handle_call(fn(call, _input) {
    process.send(
      seen,
      Seen(
        tool.correlation(call),
        tool.request_id(call),
        tool.idempotency_key(call),
      ),
    )
    Ok(tool.complete(correlation.to_string(tool.correlation(call))))
  })
}

fn whoami() -> tool.Definition(Nil, String) {
  tool.define("whoami", no_input(), codec.string())
}

fn whoami_request() -> request.Request(BitArray) {
  testing.request("tools/call", [
    #("name", json.string("whoami")),
    #("arguments", json.object([])),
  ])
}

/// TH-7: a Relay client's correlation reaches the server over HTTP, and
/// every server event of the call carries it.
pub fn client_correlation_names_the_server_side_of_the_call_test() {
  let label = "carried-http"
  let events = process.new_subject()
  let forward = fn(name, listener, correlation) {
    case listener {
      Some(found) if found == label -> process.send(events, #(name, correlation))
      _ -> Nil
    }
  }
  let attachments = [
    sinal.observe(telemetry.request_admitted_event(), fn(_, m) {
      forward("admitted", m.listener, m.correlation)
    }),
    sinal.observe(telemetry.invocation_started_event(), fn(_, m) {
      forward("started", m.listener, m.correlation)
    }),
    sinal.observe(telemetry.invocation_completed_event(), fn(_, m) {
      forward("completed", m.listener, m.correlation)
    }),
    sinal.observe(telemetry.exchange_closed_event(), fn(_, m) {
      forward("closed", m.listener, m.correlation)
    }),
  ]
  let seen = process.new_subject()
  let listener =
    http.new(server.new([seen_tool(seen)]))
    |> http.with_label(label)
    |> started
  let peer = connect(listener)
  let assert Ok(tag) = correlation.from_string("question-41")

  let assert Ok(client.Succeeded("question-41", _)) =
    client.call(client.with_correlation(peer, tag), whoami(), Nil)
  let assert Ok(Seen(correlation: found, request_id: tool.StringId(id), ..)) =
    process.receive(seen, 1000)
  found |> should.equal(tag)
  string.starts_with(id, "relay-") |> should.be_true
  let names =
    list.map(["admitted", "started", "completed", "closed"], fn(_) {
      let assert Ok(#(name, correlation)) = process.receive(events, 1000)
      correlation |> should.equal(tag)
      name
    })
  list.sort(names, string.compare)
  |> should.equal(["admitted", "closed", "completed", "started"])

  // A correlation that is not visible ASCII is not sent; the server mints.
  let local = correlation.from_key("two words")
  let assert Ok(client.Succeeded(minted, _)) =
    client.call(client.with_correlation(peer, local), whoami(), Nil)
  let assert True = minted != "two words"
  string.length(minted) |> should.equal(32)

  client.close(peer)
  http.stop(listener)
  list.each(attachments, fn(attachment) {
    let assert Ok(Nil) = sinal.detach(attachment)
  })
}

/// A client view's idempotency key reaches the handler, so a retry
/// through the same view is recognisable; the JSON-RPC id stays fresh.
pub fn idempotency_key_view_reaches_the_handler_test() {
  let seen = process.new_subject()
  let listener = http.new(server.new([seen_tool(seen)])) |> started
  let peer = connect(listener)
  let retrying = client.with_idempotency_key(peer, "order-1001")

  let assert Ok(client.Succeeded(_, _)) = client.call(retrying, whoami(), Nil)
  let assert Ok(client.Succeeded(_, _)) = client.call(retrying, whoami(), Nil)
  let assert Ok(first) = process.receive(seen, 1000)
  let assert Ok(second) = process.receive(seen, 1000)
  first.idempotency_key |> should.equal(Some("order-1001"))
  second.idempotency_key |> should.equal(Some("order-1001"))
  let assert True = first.request_id != second.request_id

  let assert Ok(client.Succeeded(_, _)) = client.call(peer, whoami(), Nil)
  let assert Ok(plain) = process.receive(seen, 1000)
  plain.idempotency_key |> should.equal(None)

  // A key Relay cannot carry fails before it is sent.
  let assert Error(client.InvalidArguments(_)) =
    client.call(client.with_idempotency_key(peer, "two words"), whoami(), Nil)
    |> reason_support.of
  let assert Error(client.InvalidArguments(_)) =
    client.call(
      client.with_idempotency_key(peer, string.repeat("k", 129)),
      whoami(),
      Nil,
    )
    |> reason_support.of
  process.receive(seen, 100) |> should.equal(Error(Nil))
  client.close(peer)
  http.stop(listener)
}

fn call_with_meta(extra: List(#(String, json.Json))) -> BitArray {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", json.int(5)),
    #("method", json.string("tools/call")),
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
            ..extra
          ]),
        ),
        #("name", json.string("whoami")),
        #("arguments", json.object([])),
      ]),
    ),
  ])
  |> json.to_string
  |> bit_array.from_string
}

/// An idempotency key the server cannot accept refuses the request as
/// invalid params instead of being dropped, so a retry never silently
/// becomes new work.
pub fn invalid_idempotency_key_refuses_the_request_test() {
  let seen = process.new_subject()
  let handler = http.new(server.new([seen_tool(seen)])) |> mounted
  let key = "io.github.gleam-dream/idempotency-key"
  [
    json.string(""),
    json.string(string.repeat("k", 129)),
    json.string("two words"),
    json.int(7),
  ]
  |> list.each(fn(invalid) {
    let response =
      http.handle(
        handler,
        request.set_body(whoami_request(), call_with_meta([#(key, invalid)])),
      )
    string.contains(testing.body_text(response), "-32602") |> should.be_true
  })
  process.receive(seen, 100) |> should.equal(Error(Nil))

  let accepted =
    http.handle(
      handler,
      request.set_body(
        whoami_request(),
        call_with_meta([#(key, json.string(string.repeat("k", 128)))]),
      ),
    )
  accepted.status |> should.equal(200)
  let assert Ok(found) = process.receive(seen, 1000)
  found.idempotency_key |> should.equal(Some(string.repeat("k", 128)))
}

pub fn integer_request_ids_reach_the_handler_as_integers_test() {
  let seen = process.new_subject()
  let handler = http.new(server.new([seen_tool(seen)])) |> mounted
  let response =
    http.handle(handler, request.set_body(whoami_request(), call_with_meta([])))
  response.status |> should.equal(200)
  let assert Ok(Seen(request_id: id, ..)) = process.receive(seen, 1000)
  id |> should.equal(tool.IntegerId(5))
}

/// The endpoint's builder wins over the client's header, which wins over a
/// fresh value; a header Relay cannot accept is ignored.
pub fn endpoint_correlation_precedence_test() {
  let seen = process.new_subject()
  let handler =
    http.new(server.new([seen_tool(seen)]))
    |> http.with_correlation(fn(request) {
      request.get_header(request, "x-request-id")
      |> result.try(fn(raw) {
        correlation.from_string(raw) |> result.replace_error(Nil)
      })
      |> option.from_result
    })
    |> mounted
  let answer = fn(request) {
    let response = http.handle(handler, request)
    response.status |> should.equal(200)
    let assert Ok(Seen(correlation: found, ..)) = process.receive(seen, 1000)
    correlation.to_string(found)
  }

  whoami_request()
  |> request.set_header("x-request-id", "from-app")
  |> request.set_header("x-correlation-id", "from-client")
  |> answer
  |> should.equal("from-app")
  whoami_request()
  |> request.set_header("x-correlation-id", "from-client")
  |> answer
  |> should.equal("from-client")
  let assert 32 =
    whoami_request()
    |> request.set_header("x-correlation-id", string.repeat("x", 129))
    |> answer
    |> string.length
  let assert 32 = whoami_request() |> answer |> string.length
}

/// A view without a correlation mints one per call, sends
/// it, and tags its own `client.call` event with it, so client and server
/// share one correlation; two calls get two.
pub fn uncorrelated_client_mints_the_call_correlation_test() {
  let calls = process.new_subject()
  let attachment =
    sinal.observe(telemetry.client_call_event(), fn(_, m) {
      case m.client {
        Some("minting-client") -> process.send(calls, m.correlation)
        _ -> Nil
      }
    })
  let seen = process.new_subject()
  let listener = http.new(server.new([seen_tool(seen)])) |> started
  let assert Ok(config) =
    client.http(
      "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/",
    )
  let assert Ok(peer) =
    config |> client.with_label("minting-client") |> client.connect

  let assert Ok(client.Succeeded(first, _)) = client.call(peer, whoami(), Nil)
  let assert Ok(client.Succeeded(second, _)) = client.call(peer, whoami(), Nil)
  let assert Ok(first_event) = process.receive(calls, 1000)
  let assert Ok(second_event) = process.receive(calls, 1000)
  correlation.to_string(first_event) |> should.equal(first)
  correlation.to_string(second_event) |> should.equal(second)
  let assert True = first != second

  client.close(peer)
  http.stop(listener)
  let assert Ok(Nil) = sinal.detach(attachment)
}

@external(erlang, "relay_http_ffi", "suspend_stream_writer")
fn suspend_stream_writer(port: Int) -> Result(process.Pid, String)

@external(erlang, "relay_http_ffi", "resume_stream_writer")
fn resume_stream_writer(pid: process.Pid) -> Nil

pub fn finite_deadline_stops_a_suspended_stream_writer_test() {
  let notices = process.new_subject()
  let work =
    tool.define("held_stream", no_input(), no_input())
    |> tool.handle_call(fn(call, _) {
      let release = process.new_subject()
      process.send(notices, release)
      tool.report_progress(call, 1.0, None, None)
      let _ = process.receive(release, 2000)
      Ok(tool.complete(Nil))
    })
  let listener =
    http.new(server.new([work]))
    |> http.with_request_timeout(duration.milliseconds(200))
    |> http.with_cancellation_grace(duration.milliseconds(30))
    |> http.with_max_concurrent_requests(1)
    |> started
  let assert Ok(connection) =
    send_and_hold(
      http.port(listener),
      "POST",
      headers_with_name("tools/call", "held_stream", "text/event-stream"),
      progress_call_envelope("held_stream"),
    )
  let assert Ok(release) = process.receive(notices, 1000)
  let assert Ok(_) = read_until(connection, <<"notifications/progress">>, 1000)
  let assert Ok(writer) = suspend_stream_writer(http.port(listener))
  let monitor = process.monitor(writer)
  let stopped =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(500)
  resume_stream_writer(writer)
  let _ = abort_connection(connection)
  process.send(release, Nil)
  http.stop(listener)
  let _ = process.demonitor_process(monitor)
  stopped |> should.equal(Ok(Nil))
}

pub fn subscription_keeps_context_owner_after_admission_deadline_test() {
  let contexts = process.new_subject()
  let listener =
    http.new_with_context(server.new([]), fn(_) {
      let mailbox = process.new_subject()
      process.send(contexts, mailbox)
      Ok(mailbox)
    })
    |> http.with_request_timeout(duration.milliseconds(80))
    |> http.with_cancellation_grace(duration.milliseconds(20))
    |> http.with_sse_keepalive(duration.milliseconds(10))
    |> started
  let peer = connect(listener)
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let assert Ok(mailbox) = process.receive(contexts, 1000)
  let assert Ok(owner) = process.subject_owner(mailbox)
  let monitor = process.monitor(owner)
  // Waiting for a notification times out beyond the admitted request budget;
  // the following real event proves the subscription remains usable.
  process.sleep(150)
  client.next_notification(subscription, duration.milliseconds(150))
  |> should.equal(Ok(None))
  let owner_alive = process.is_alive(owner)
  http.notify(listener, subscriptions.ToolsListChanged)
  let event = client.next_notification(subscription, duration.seconds(1))
  client.close_subscription(subscription)
  client.close(peer)
  let stopped =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  http.stop(listener)
  owner_alive |> should.be_true
  event |> should.equal(Ok(Some(subscriptions.ToolsListChanged)))
  stopped |> should.equal(Ok(Nil))
}

pub fn finite_stream_keeps_callback_subject_until_handler_finishes_test() {
  let contexts = process.new_subject()
  let entered = process.new_subject()
  let work =
    tool.define("subject_stream", no_input(), no_input())
    |> tool.handle_call(fn(call, _) {
      let release = process.new_subject()
      process.send(entered, release)
      tool.report_progress(call, 1.0, None, None)
      let _ = process.receive(release, 1000)
      let assert Ok(owner) = process.subject_owner(tool.context(call))
      case process.is_alive(owner) {
        True -> Ok(tool.complete(Nil))
        False -> panic as "Request context owner died before streamed invocation"
      }
    })
  let listener =
    http.new_with_context(server.new([work]), fn(_) {
      let mailbox = process.new_subject()
      process.send(contexts, mailbox)
      Ok(mailbox)
    })
    |> started
  let assert Ok(connection) =
    send_and_hold(
      http.port(listener),
      "POST",
      headers_with_name("tools/call", "subject_stream", "text/event-stream"),
      progress_call_envelope("subject_stream"),
    )
  let assert Ok(release) = process.receive(entered, 1000)
  let assert Ok(mailbox) = process.receive(contexts, 1000)
  let assert Ok(owner) = process.subject_owner(mailbox)
  let monitor = process.monitor(owner)
  let assert Ok(_) = read_until(connection, <<"notifications/progress">>, 1000)
  let alive = process.is_alive(owner)
  process.send(release, Nil)
  let result = read_until(connection, <<"\"result\"">>, 1000)
  let stopped =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  let _ = abort_connection(connection)
  http.stop(listener)
  alive |> should.be_true
  result |> should.be_ok
  stopped |> should.equal(Ok(Nil))
}

pub fn expired_observer_cannot_start_application_handler_test() {
  let blocked = process.new_subject()
  let invoked = process.new_subject()
  let answered = process.new_subject()
  let label = "blocked-start-observer"
  let attachment =
    sinal.observe(telemetry.invocation_started_event(), fn(_, meta) {
      case meta.listener {
        Some(found) if found == label -> {
          let release = process.new_subject()
          process.send(blocked, release)
          let _ = process.receive(release, 2000)
          Nil
        }
        _ -> Nil
      }
    })
  let work =
    tool.define("observer_probe", no_input(), no_input())
    |> tool.handle(fn(_) {
      process.send(invoked, Nil)
      Ok(Nil)
    })
  let endpoint =
    http.new(server.new([work]))
    |> http.with_label(label)
    |> http.with_request_timeout(duration.milliseconds(30))
    |> http.with_cancellation_grace(duration.milliseconds(500))
    |> mounted
  let caller =
    process.spawn_unlinked(fn() {
      http.handle(
        endpoint,
        testing.request("tools/call", [
          #("name", json.string("observer_probe")),
          #("arguments", json.object([])),
        ]),
      )
      |> fn(reply) { process.send(answered, reply.status) }
    })
  let assert Ok(release) = process.receive(blocked, 1000)
  let reply = process.receive(answered, 1000)
  process.send(release, Nil)
  let late = process.receive(invoked, 100)
  let assert Ok(Nil) = sinal.detach(attachment)
  http.stop(endpoint)
  process.kill(caller)
  reply |> should.equal(Ok(504))
  late |> should.equal(Error(Nil))
}

pub fn blocked_cancellation_observer_preserves_handler_grace_test() {
  let blocked = process.new_subject()
  let cancelled = process.new_subject()
  let started = process.new_subject()
  let answered = process.new_subject()
  let label = "blocked-cancellation-observer"
  let hold = fn(listener) {
    case listener {
      Some(found) if found == label -> {
        let release = process.new_subject()
        process.send(blocked, release)
        let _ = process.receive(release, 2000)
        Nil
      }
      _ -> Nil
    }
  }
  let attachments = [
    sinal.observe(telemetry.invocation_cancelled_event(), fn(_, meta) {
      hold(meta.listener)
    }),
    sinal.observe(telemetry.invocation_crashed_event(), fn(_, meta) {
      hold(meta.listener)
    }),
  ]
  let work =
    tool.define("cancel_observer", no_input(), no_input())
    |> tool.handle_call(fn(call, _) {
      let finish = process.new_subject()
      process.send(started, finish)
      let cancellation = process.selector_receive(tool.cancelled(call), 2000)
      process.send(cancelled, cancellation)
      let _ = process.receive(finish, 2000)
      Ok(tool.complete(Nil))
    })
  let endpoint =
    http.new(server.new([work]))
    |> http.with_label(label)
    |> http.with_request_timeout(duration.milliseconds(30))
    |> http.with_cancellation_grace(duration.milliseconds(300))
    |> mounted
  let caller =
    process.spawn_unlinked(fn() {
      http.handle(
        endpoint,
        testing.request("tools/call", [
          #("name", json.string("cancel_observer")),
          #("arguments", json.object([])),
        ]),
      )
      |> fn(reply) { process.send(answered, reply.status) }
    })
  let assert Ok(finish) = process.receive(started, 1000)
  let assert Ok(release) = process.receive(blocked, 1000)
  let observed = process.receive(cancelled, 100)
  process.send(release, Nil)
  process.send(finish, Nil)
  let reply = process.receive(answered, 1000)
  list.each(attachments, fn(attachment) {
    let assert Ok(Nil) = sinal.detach(attachment)
  })
  http.stop(endpoint)
  process.kill(caller)
  reply |> should.equal(Ok(504))
  observed |> should.equal(Ok(Ok(Nil)))
}

pub fn killed_invocation_keeps_the_protocol_failure_response_test() {
  let started = process.new_subject()
  let answered = process.new_subject()
  let work =
    tool.define("killed_invocation", no_input(), no_input())
    |> tool.handle(fn(_) {
      process.send(started, process.self())
      process.sleep_forever()
      Ok(Nil)
    })
  let endpoint = http.new(server.new([work])) |> mounted
  let caller =
    process.spawn_unlinked(fn() {
      http.handle(
        endpoint,
        testing.request("tools/call", [
          #("name", json.string("killed_invocation")),
          #("arguments", json.object([])),
        ]),
      )
      |> process.send(answered, _)
    })
  let assert Ok(worker) = process.receive(started, 1000)
  process.kill(worker)
  let reply = process.receive(answered, 1000)
  http.stop(endpoint)
  process.kill(caller)
  let assert Ok(reply) = reply
  reply.status |> should.equal(200)
  testing.body_text(reply) |> string.contains("-32603") |> should.be_true
}
