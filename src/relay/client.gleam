//// An MCP client for the `2026-07-28` revision, over Streamable HTTP, a
//// local stdio child process, or a server in the same VM.
////
//// Say where the server is, make a `Config` of it, and `connect`:
////
//// - `endpoint(url)`, then `http`;
//// - `command(executable, arguments)`, then `stdio`;
//// - `in_process(server, context)`.
////
//// Settings that only HTTP has are set on the `Endpoint`, before `http`, and
//// those that only a child process has on the `Command`, before `stdio`. The
//// settings that every client has are set on the `Config`. Then:
////
//// - `call(client, definition, input)` calls a tool with the same
////   `relay/tool.Definition` the server registered, and decodes its output;
//// - `list_tools` and `call_discovered` serve tools known only at runtime;
//// - `read_resource`, `get_prompt`, `complete`, `discover`, the listings,
////   `listen` and the raw `call_raw` and `list_raw` cover the rest.
////
//// Every operation returns `Result(_, Error)`. `Error` is opaque: branch on
//// `kind(error)` or `evidence(error)`, match the HTTP status, the JSON-RPC
//// error or the transport failure with its submission `Evidence` in
//// `reason(error)`, and log `describe_error(error)` with
//// `error_correlation(error)`, the correlation the call was sent with,
//// which finds the server's events for it. A tool's own failure is not an `Error`: it is the `ToolFailed`
//// result.
////
//// Per-call controls are views on the client: `with_deadline`,
//// `with_cancellation`, `with_correlation` and `with_idempotency_key` return a
//// new handle over the same connection, and every operation through it
//// honours them. In MCP `2026-07-28` closing the connection cancels a
//// request, so a deadline or a cancellation that ends an HTTP call closes
//// that call's connection, and the server stops its handler; the next call
//// reconnects.
////
//// A view's correlation travels to the server: in the request's `_meta`
//// under `io.github.gleam-dream/correlation` on every transport, and over
//// HTTP also in the `x-correlation-id` header. A Relay server tags that
//// request's events with it and hands it to the handler and the verifier.
//// A view without a correlation mints a fresh one per request and sends
//// that, so the client's `[relay, client, call]` event and the server's
//// events always share one, and so does a failed call's `error_correlation`.
//// A listing, or a call and its `resume`, is one call: its requests share the
//// correlation. Only a correlation of visible ASCII characters
//// (`!` to `~`) is sent; the server mints its own for any other. The server treats the value as
//// untrusted telemetry and never uses it to authorize anything.
////
//// ```gleam
//// import gleam/result
//// import relay/client
//// import relay/tool
////
//// pub fn greet(
////   greet: tool.Definition(String, String),
//// ) -> Result(String, client.Error) {
////   use endpoint <- result.try(client.endpoint("http://127.0.0.1:3000/"))
////   use peer <- result.try(client.http(endpoint) |> client.connect)
////   let outcome = client.call(peer, greet, "Ada")
////   client.close(peer)
////   case outcome {
////     Ok(client.Succeeded(text, _)) -> Ok(text)
////     Ok(_) -> Ok("the tool did not answer")
////     Error(error) -> Error(error)
////   }
//// }
//// ```
////
//// | Setting | Default | Setter |
//// | --- | --- | --- |
//// | request timeout | 30 s | `with_timeout`, per call `with_deadline` |
//// | connect over HTTP | 10 s | `with_http_client`, on the `Endpoint` |
//// | start of a stdio child | 10 s | `with_connect_timeout`, on the `Command` |
//// | HTTP listen stream lifetime | 1 h | `with_listen_timeout`, on the `Endpoint`, per call `with_deadline` |
//// | response size | 1 MiB | `with_max_response_bytes` |
//// | HTTP request size | 1 MiB, then `InvalidArguments` | HTTP Gun's `with_max_request_body_bytes`, on a `Lent` client |
//// | listings | 256 pages, 10,000 items | `with_listing_limits` |
//// | stdio pending calls | 64, then `TooManyPendingCalls` | `with_max_pending_calls`, on the `Command` |
//// | time for a stdio child to finish after `close` | 10 s | `with_exit_grace`, on the `Command` |
//// | input methods advertised | none | `with_input_methods` |
//// | headers over plain HTTP to a non-loopback host | refused | `allow_plaintext_headers`, on the `Endpoint` |
//// | retries | none: decide with `evidence` | |

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/uri
import http_gun
import http_gun/body
import http_gun/cancellation.{type Token}
import http_gun/config as gun_config
import http_gun/deadline.{type Deadline}
import http_gun/destination
import http_gun/error as gun_error
import json/blueprint/codec
import json/blueprint/value.{type Value}
import relay/completion
import relay/content.{type ContentBlock, type ResourceContents}
import relay/internal/carrier
import relay/internal/client_http_owner as http_owner
import relay/internal/core
import relay/internal/emit
import relay/internal/exchanges
import relay/internal/header_value
import relay/internal/parameter_header
import relay/internal/protocol/v2026_07_28 as v2026
import relay/internal/subscriptions_state as subs
import relay/internal/transport/stdio_client
import relay/internal/wait
import relay/internal/wire
import relay/prompts
import relay/reducer.{type ExchangeId}
import relay/resources
import relay/runtime
import relay/server.{type Server}
import relay/subscriptions.{type Notification}
import relay/telemetry
import relay/tool
import sinal/correlation.{type Correlation}

const protocol_version = "2026-07-28"

// --- configuration -----------------------------------------------------------

type Target {
  HttpTarget(endpoint: Endpoint)
  StdioTarget(command: Command)
  InProcessTarget(open: fn(Int) -> Result(Peer, Nil))
}

/// An MCP server on HTTP, with the settings that only an HTTP client has. Build
/// it with `endpoint`, and turn it into a `Config` with `http`.
pub opaque type Endpoint {
  Endpoint(
    secure: Bool,
    host: String,
    port: Int,
    path: String,
    headers: Option(fn() -> List(#(String, String))),
    plaintext_headers: Bool,
    listen_timeout: Duration,
    http_client: HttpClient,
  )
}

/// Whose HTTP client sends the requests, set with `with_http_client`.
pub type HttpClient {
  /// Relay starts a client for this connection and ends it with `close`.
  /// `connect_timeout` bounds connecting. `ca_cert_file` names a PEM file whose
  /// CA certificates are trusted for HTTPS instead of the system's; `connect`
  /// refuses it for an `http://` URL with `InvalidConfig(CaCertFile)`.
  Own(connect_timeout: Duration, ca_cert_file: Option(String))
  /// Relay sends through this client, sharing its pool, trust, connect timeout,
  /// destination policy, cassettes and telemetry. Relay narrows each request to
  /// the URL's host and never stops the client. A deadline, a cancellation
  /// token and a body limit on this client apply too. Its request timeout does
  /// not: Relay's own time limits replace it. Its idle timeout applies to a
  /// `listen` stream only.
  ///
  /// Such a body limit (`http_gun.with_body_limit`) counts every byte of a
  /// response, so it also ends a `listen` stream once the stream has carried
  /// that many bytes, with `ResponseTooLarge`. Set `with_max_response_bytes`
  /// instead: for a `listen` stream it limits each event.
  Lent(client: http_gun.Client)
}

/// A program to launch as a stdio child, with the settings that only such a
/// child has. Build it with `command`, and turn it into a `Config` with `stdio`.
pub opaque type Command {
  Command(
    program: fn() -> #(String, List(String)),
    environment: fn() -> List(#(String, String)),
    connect_timeout: Duration,
    exit_grace: Duration,
    max_pending_calls: Int,
  )
}

/// How to reach a server. Build it with `http`, `stdio` or `in_process`;
/// `connect` validates it.
pub opaque type Config {
  Config(
    target: Target,
    timeout: Duration,
    max_response_bytes: Int,
    input_methods: List(tool.InputMethod),
    max_listing_pages: Int,
    max_listing_items: Int,
    label: Option(String),
  )
}

fn defaults(target: Target) -> Config {
  Config(
    target: target,
    timeout: duration.seconds(30),
    max_response_bytes: 1_048_576,
    input_methods: [],
    max_listing_pages: 256,
    max_listing_items: 10_000,
    label: None,
  )
}

@external(erlang, "relay_url_ffi", "valid_ipv6")
fn valid_ipv6(host: String) -> Bool

@external(erlang, "relay_url_ffi", "path_without_controls")
fn path_without_controls(path: String) -> Bool

/// A Streamable HTTP server at an absolute `http` or `https` URL, such as
/// `"https://mcp.example.com/mcp"`. A URL with userinfo, a query or a
/// fragment fails with `InvalidConfig(Url)`; a missing path becomes `/`.
///
/// ```gleam
/// use endpoint <- result.try(client.endpoint("https://mcp.example.com/mcp"))
/// endpoint
/// |> client.with_headers(fn() { [#("authorization", "Bearer " <> token())] })
/// |> client.http
/// |> client.with_timeout(duration.seconds(5))
/// |> client.connect
/// ```
pub fn endpoint(url: String) -> Result(Endpoint, Error) {
  parse_http_url(url) |> result.replace_error(config_error(Url))
}

/// A client of the server at this endpoint.
pub fn http(endpoint: Endpoint) -> Config {
  defaults(HttpTarget(endpoint))
}

fn parse_http_url(url: String) -> Result(Endpoint, Nil) {
  use parsed <- result.try(parse_uri(url))
  use scheme <- result.try(option.to_result(parsed.scheme, Nil))
  let secure = string.lowercase(scheme) == "https"
  use host <- result.try(option.to_result(parsed.host, Nil))
  let port = case parsed.port {
    Some(port) -> port
    None if secure -> 443
    None -> 80
  }
  let path = case parsed.path {
    "" -> "/"
    path -> path
  }
  case
    { string.lowercase(scheme) == "http" || secure }
    && parsed.userinfo == None
    && parsed.query == None
    && parsed.fragment == None
    && valid_authority(url)
    && valid_host(host)
    && path_without_controls(path)
    && valid_percent_escapes(string.to_graphemes(path))
    && string.starts_with(path, "/")
    && port > 0
    && port < 65_536
  {
    True ->
      Ok(Endpoint(
        secure:,
        host: unbracket(host),
        port:,
        path:,
        headers: None,
        plaintext_headers: False,
        listen_timeout: duration.hours(1),
        http_client: Own(duration.seconds(10), None),
      ))
    False -> Error(Nil)
  }
}

fn parse_uri(url: String) -> Result(uri.Uri, Nil) {
  let lowered = string.lowercase(url)
  case
    string.starts_with(lowered, "http://[")
    || string.starts_with(lowered, "https://[")
  {
    False -> uri.parse(url)
    True -> {
      use #(prefix, bracketed) <- result.try(string.split_once(url, "["))
      use #(address, suffix) <- result.try(string.split_once(bracketed, "]"))
      case
        valid_ipv6(address)
        && {
          suffix == ""
          || string.starts_with(suffix, "/")
          || string.starts_with(suffix, ":")
        }
      {
        False -> Error(Nil)
        True -> {
          use parsed <- result.map(uri.parse(
            prefix <> "relay-ipv6.invalid" <> suffix,
          ))
          uri.Uri(..parsed, host: Some("[" <> address <> "]"))
        }
      }
    }
  }
}

fn valid_authority(url: String) -> Bool {
  case string.split_once(url, "://") {
    Error(Nil) -> False
    Ok(#(_, rest)) -> {
      let authority = case string.split_once(rest, "/") {
        Ok(#(authority, _)) -> authority
        Error(Nil) -> rest
      }
      authority != ""
      && !string.ends_with(authority, ":")
      && !string.contains(authority, "%")
      && !string.contains(authority, "\\")
    }
  }
}

fn valid_percent_escapes(chars: List(String)) -> Bool {
  case chars {
    [] -> True
    ["%", first, second, ..rest] ->
      is_hex(first) && is_hex(second) && valid_percent_escapes(rest)
    ["%", ..] -> False
    [_, ..rest] -> valid_percent_escapes(rest)
  }
}

fn is_hex(char: String) -> Bool {
  string.contains("0123456789abcdefABCDEF", char)
}

fn valid_host(host: String) -> Bool {
  host != ""
  && path_without_controls(host)
  && string.trim(host) == host
  && !string.contains(host, " ")
  && { !string.starts_with(host, "[") || string.ends_with(host, "]") }
}

fn unbracket(host: String) -> String {
  case string.starts_with(host, "[") && string.ends_with(host, "]") {
    True -> host |> string.drop_start(1) |> string.drop_end(1)
    False -> host
  }
}

/// A program that `stdio` launches, with its arguments. Both are held in a
/// closure, so they do not print in `string.inspect`, crash reports or logs. They
/// are never read as shell text.
///
/// ```gleam
/// client.command("my-server", ["--flag"])
/// |> client.with_environment([#("TOKEN", token)])
/// |> client.with_exit_grace(duration.seconds(60))
/// |> client.stdio
/// |> client.with_timeout(duration.seconds(5))
/// |> client.connect
/// ```
///
/// The child does not inherit this VM's environment. It receives only the
/// variables a program needs to run (`HOME`, `LOGNAME`, `PATH`, `SHELL`,
/// `TERM` and `USER`; on Windows the system and profile directories,
/// `PATH`, `TEMP` and `USERNAME`, names compared without case), and the
/// ones added with `with_environment`. The allow-list holds against the
/// environment at launch, not against an `os:putenv` that another process
/// in this VM makes while the child launches.
pub fn command(executable: String, arguments: List(String)) -> Command {
  Command(
    program: fn() { #(executable, arguments) },
    environment: fn() { [] },
    connect_timeout: duration.seconds(10),
    exit_grace: duration.seconds(10),
    max_pending_calls: 64,
  )
}

/// Adds variables to the child's environment, on top of the allow-listed ones it
/// inherits; a variable named here replaces an inherited one. Each call adds to
/// the earlier ones. The values are held in a closure, so they do not print in
/// `string.inspect`, crash reports or logs. A name must be non-empty and contain
/// no `=`, and no name or value may contain a NUL byte; `connect` refuses
/// anything else with `InvalidConfig(Environment)`.
pub fn with_environment(
  command: Command,
  variables: List(#(String, String)),
) -> Command {
  let earlier = command.environment
  Command(..command, environment: fn() { list.append(earlier(), variables) })
}

/// How long starting the child may take, 10 seconds by default. `connect`
/// refuses a time that is not positive with `InvalidConfig(ConnectTimeout)`.
pub fn with_connect_timeout(command: Command, timeout: Duration) -> Command {
  Command(..command, connect_timeout: timeout)
}

/// How long the child may run once its input has ended, which `close` does. After
/// that, the child and what it started are asked to stop with `TERM`, and two
/// seconds later they are ended with `KILL`. The time is rounded up to whole
/// seconds, and can be a second longer. Give a server more when it finishes calls
/// that take longer than this. `connect` refuses a negative time with
/// `InvalidConfig(ExitGrace)`. It has no effect on Windows; see `stdio`.
pub fn with_exit_grace(command: Command, grace: Duration) -> Command {
  Command(..command, exit_grace: grace)
}

/// How many calls and opening listens may wait for the child at once. One more
/// fails with `TooManyPendingCalls`. `connect` refuses a count below 1 with
/// `InvalidConfig(MaxPendingCalls)`.
pub fn with_max_pending_calls(command: Command, count: Int) -> Command {
  Command(..command, max_pending_calls: count)
}

/// A server launched as a local child process that speaks MCP on its
/// standard input and output.
///
/// The child ends with its client, and so does everything it started: after
/// `close`, after the process that connected crashes or is killed, and also when
/// this VM is killed. It gets time to finish first (`with_exit_grace`). When the
/// child exits by itself, what it left running is ended too. For this, Relay
/// starts the child through a small fixed `/bin/sh` script. Each child therefore
/// has four small helper processes, one of which runs `sleep` every second, and
/// sees the extra variables `PWD`, `SHLVL` and, on some systems, `_`.
///
/// This does not cover:
///
/// - a program that leaves the process group of the child, as a daemon does;
/// - Windows, and a system without `/bin/sh` or `sleep`. There the
///   executable is started by itself, and only its input ends. A child that
///   ignores that, and what it started, can keep running;
/// - the end of a VM with `halt` or `init:stop` while a child does not read a
///   large request. The VM waits until the child ends. Close the client first,
///   and the wait is at most the exit grace and four seconds;
/// - a system that can start no program for five seconds after `close`. A child
///   that ignores the end of its input then runs until this VM ends.
pub fn stdio(command: Command) -> Config {
  defaults(StdioTarget(command))
}

/// A server in this VM, served through its own `relay/runtime` with this
/// context: no socket and no child process, the same wire messages. Useful
/// for tests (`relay/testing.connect`) and for composing servers. Each
/// call copies the tool it runs into its worker, never the whole server.
///
/// At most 100 calls and listen streams may be open at once; one more fails
/// with `TooManyPendingCalls(100)`. `with_max_response_bytes` limits the
/// size of a request here, and nothing limits a response. A call or a stream
/// whose caller exits is cancelled.
pub fn in_process(server: Server(context), context: context) -> Config {
  defaults(
    InProcessTarget(fn(max_frame_bytes) {
      in_process_peer(server, context, max_frame_bytes)
    }),
  )
}

/// How long one request may take, including dynamic headers. A view's
/// `with_deadline` can shorten it. For subscriptions this bounds opening and
/// acknowledgement; an established HTTP stream lasts until the listen
/// timeout. A tool may work in silence for all of this time.
pub fn with_timeout(config: Config, timeout: Duration) -> Config {
  Config(..config, timeout: timeout)
}

/// How long an established HTTP `listen` stream stays open. The stream
/// ends with `TimedOut` when the time is up; reopen it with `listen`. A view's
/// earlier `with_deadline` ends it with `DeadlinePassed` instead. Every HTTP
/// request needs a finite bound, so a stream cannot stay open forever.
///
/// A stream on which nothing arrives for 30 seconds ends with `TimedOut` too,
/// because silence is the only sign of a lost connection. A Relay server sends a
/// keepalive every 15 seconds. For a server that stays silent longer, lend a
/// client with a longer `http_gun/config.with_idle_timeout`.
pub fn with_listen_timeout(endpoint: Endpoint, timeout: Duration) -> Endpoint {
  Endpoint(..endpoint, listen_timeout: timeout)
}

/// The largest response, or listen event, the client reads. Over HTTP, an
/// event of a `listen` stream that arrives in many pieces costs time that grows
/// with the square of its size.
pub fn with_max_response_bytes(config: Config, bytes: Int) -> Config {
  Config(..config, max_response_bytes: bytes)
}

/// Advertises the server-initiated input methods this application will
/// answer itself; a request for another method fails with
/// `UnsupportedInputRequest`.
pub fn with_input_methods(
  config: Config,
  methods: List(tool.InputMethod),
) -> Config {
  Config(..config, input_methods: methods)
}

/// Bounds the listings: at most `pages` pages and `items` items.
pub fn with_listing_limits(config: Config, pages: Int, items: Int) -> Config {
  Config(..config, max_listing_pages: pages, max_listing_items: items)
}

/// Adds headers to every HTTP request, computed per request so a
/// refreshing token source plugs in:
/// `with_headers(endpoint, fn() { [#("authorization", "Bearer " <> token())] })`.
/// The callback runs in a temporary request-owned process within the request
/// budget. It returns header data; do not return or retain resources whose
/// lifetime depends on that temporary process. Cancellation and caller exit
/// terminate blocked acquisition. A callback crash returns
/// `InvalidConfig(Headers)` without exception details. Captured application
/// resources remain borrowed; detached work and remote effects are not adopted.
///
/// Header names must be lowercase. Over plain `http://`, a client with
/// headers reaches only loopback addresses unless `allow_plaintext_headers`.
pub fn with_headers(
  endpoint: Endpoint,
  headers: fn() -> List(#(String, String)),
) -> Endpoint {
  Endpoint(..endpoint, headers: Some(headers))
}

/// Lets a client with headers send them over plain `http://` to a
/// non-loopback host, where anyone on the path can read them.
pub fn allow_plaintext_headers(endpoint: Endpoint) -> Endpoint {
  Endpoint(..endpoint, plaintext_headers: True)
}

/// Chooses the HTTP client that sends the requests. The default is Relay's
/// own, with a connect timeout of 10 seconds and the CA certificates of the
/// system. A later call replaces the choice.
///
/// ```gleam
/// endpoint |> client.with_http_client(client.Lent(gun))
/// endpoint
/// |> client.with_http_client(client.Own(
///   connect_timeout: duration.seconds(3),
///   ca_cert_file: Some("ca.pem"),
/// ))
/// ```
pub fn with_http_client(endpoint: Endpoint, client: HttpClient) -> Endpoint {
  Endpoint(..endpoint, http_client: client)
}

/// The `client` label in Relay's client telemetry, and the HTTP Gun label of
/// a client Relay starts.
pub fn with_label(config: Config, label: String) -> Config {
  Config(..config, label: Some(label))
}

// --- errors ------------------------------------------------------------------

/// The setting `connect` refused.
pub type ConfigField {
  Url
  RequestTimeout
  ConnectTimeout
  ListenTimeout
  MaxResponseBytes
  ListingLimits
  CaCertFile
  MaxPendingCalls
  Headers
  Environment
  ExitGrace
}

/// Whether the server may have received a request.
pub type Evidence {
  /// Nothing reached the server; sending again cannot duplicate an effect.
  NotSent
  /// The request may have reached the server, which may have acted on it.
  MaybeSent
  /// The server received the request and answered it, or refused it.
  Completed
}

/// Why an operation failed, with the call it failed in. It is opaque so
/// that context can grow without breaking a match: ask `is_retryable` whether
/// to send again, read the failure with `reason`, the classification with
/// `kind` and `evidence`, and the correlation the call was sent with, which
/// finds the server's events for it, with `error_correlation`. An error from
/// `http`, `connect` or a bad setting precedes any call and carries a fresh
/// correlation that no server saw.
pub opaque type Error {
  Failed(reason: Reason, correlation: Correlation)
}

/// What went wrong. It may gain variants in a minor release: match variants
/// of `reason(error)` with a `_` arm. Ask `is_retryable` whether to send the
/// request again.
///
/// Once a view's token is cancelled (`Cancelled`), its deadline has passed
/// (`DeadlinePassed`) or the client is closed (`ClientClosed`), every later call
/// through the same client value fails too. After `TimedOut` and
/// `ConnectionClosed` a new call can succeed.
pub type Reason {
  InvalidConfig(field: ConfigField)
  /// The connection or the child process could not be established.
  ConnectFailed
  /// The HTTP client's own side refused the request: its destination policy
  /// refused the host, or the signer of its client certificate did not sign.
  /// `is_retryable` is `False`, because a policy does not change by itself. A
  /// later attempt may succeed when the policy refused an address that the
  /// host's name resolved to, or when the signer could not be reached; your
  /// program decides whether to try.
  Refused
  /// A time limit of the configuration ended the call or the stream: the
  /// request, connect or listen timeout, or the idle timeout of an HTTP `listen`
  /// stream. A new call gets a new limit.
  TimedOut(evidence: Evidence)
  /// The view's own deadline (`with_deadline`) has passed, or the deadline of a
  /// `Lent` HTTP Gun client. When a deadline and a time limit fall on the same
  /// moment, this is the reason.
  DeadlinePassed(evidence: Evidence)
  /// The view's token (`with_cancellation`) was cancelled, or the stream was
  /// closed.
  Cancelled(evidence: Evidence)
  /// The server or the network ended this request or stream.
  ConnectionClosed(evidence: Evidence)
  /// The client was closed, by `close` or because what it needs is gone for
  /// good: its stdio child, its in-process runtime, the connection pool that
  /// Relay started, or the process that connected it (see `connect`). Unless you
  /// closed it yourself, `connect` again. A `Lent` HTTP Gun client can come back
  /// under its supervisor, so its end is
  /// `ConnectionClosed`.
  ClientClosed(evidence: Evidence)
  ResponseTooLarge(limit: Int)
  TooManyPendingCalls(limit: Int)
  /// The server answered with a non-success HTTP status and no JSON-RPC
  /// error; a 401 or 403 carries its `WWW-Authenticate` challenge.
  HttpStatus(status: Int, www_authenticate: Option(String))
  /// The server answered with a JSON-RPC error object.
  RpcError(code: Int, message: String, data: Option(Value))
  /// The response broke the protocol; `detail` is for logs only.
  MalformedResponse(detail: String)
  /// The server does not support the `2026-07-28` revision.
  UnsupportedVersion(supported: List(String))
  /// The server asked for an input method this client did not advertise.
  UnsupportedInputRequest(method: String)
  /// The arguments could not be encoded, are not a JSON object, or make the
  /// request larger than the transport sends; `detail` is for logs only.
  InvalidArguments(detail: String)
  /// `resume` needs exactly one JSON object response per request key.
  InvalidInputResponses
  ListingLimitExceeded(limit: Int)
}

/// The failure, to match on.
///
/// ```gleam
/// case client.reason(error) {
///   client.HttpStatus(401, Some(challenge)) -> reauthorize(challenge)
///   _ -> Nil
/// }
/// ```
pub fn reason(error: Error) -> Reason {
  error.reason
}

/// The correlation the failed operation was sent with: the view's
/// (`with_correlation`), else the one minted for that call. Log it to find
/// the server's events for the request, or hand it to the caller who
/// reports the failure.
///
/// ```gleam
/// case client.call(peer, greet, "Ada") {
///   Error(error) ->
///     log.warning(
///       client.describe_error(error)
///       <> " correlation="
///       <> correlation.to_string(client.error_correlation(error)),
///     )
///   Ok(_) -> Nil
/// }
/// ```
pub fn error_correlation(error: Error) -> Correlation {
  error.correlation
}

/// An error for tests and fakes: `reason` as the failure of the call that
/// carried `correlation`. `relay/testing.error` supplies a fresh one.
pub fn new_error(reason: Reason, correlation: Correlation) -> Error {
  Failed(reason, correlation)
}

/// The closed classification of an `Error`. It never gains variants.
pub type Kind {
  /// Fix the configuration.
  Configuration
  /// The server could not be reached, the connection broke, or the client is
  /// closed.
  Unreachable
  Timeout
  Cancellation
  /// Too many calls were waiting.
  Overloaded
  /// The server refused the request with an HTTP status.
  Rejected
  /// The server answered with a JSON-RPC error or broke the protocol.
  Protocol
  /// Fix the arguments or the input responses.
  InvalidInput
  /// A response or listing exceeded its bound.
  TooLarge
}

/// The closed classification of an error, for example to choose a status or a
/// message. It does not say whether to send the request again: a passed
/// deadline is a `Timeout`, a closed client and a refused host are
/// `Unreachable`, and none of them is retryable. Ask `is_retryable`.
pub fn kind(error: Error) -> Kind {
  case error.reason {
    InvalidConfig(_) -> Configuration
    ConnectFailed | Refused | ConnectionClosed(_) | ClientClosed(_) ->
      Unreachable
    TimedOut(_) | DeadlinePassed(_) -> Timeout
    Cancelled(_) -> Cancellation
    TooManyPendingCalls(_) -> Overloaded
    HttpStatus(..) -> Rejected
    RpcError(..)
    | MalformedResponse(_)
    | UnsupportedVersion(_)
    | UnsupportedInputRequest(_) -> Protocol
    InvalidArguments(_) | InvalidInputResponses -> InvalidInput
    ResponseTooLarge(_) | ListingLimitExceeded(_) -> TooLarge
  }
}

/// Whether the server may have received the request. `NotSent` says that sending
/// again cannot duplicate an effect, not that it can succeed: ask
/// `is_retryable`.
///
/// An HTTP server error without a JSON-RPC error, such as a gateway's 502 or
/// 504, is `MaybeSent`: the server may have done the work. 501, 503 and 505
/// refuse the request and are `Completed`, as every status below 500 is.
pub fn evidence(error: Error) -> Evidence {
  case error.reason {
    InvalidConfig(_)
    | ConnectFailed
    | Refused
    | TooManyPendingCalls(_)
    | InvalidArguments(_)
    | InvalidInputResponses -> NotSent
    TimedOut(evidence)
    | DeadlinePassed(evidence)
    | Cancelled(evidence)
    | ConnectionClosed(evidence)
    | ClientClosed(evidence) -> evidence
    ResponseTooLarge(_) | MalformedResponse(_) -> MaybeSent
    HttpStatus(status, _) -> status_evidence(status)
    RpcError(..)
    | UnsupportedVersion(_)
    | UnsupportedInputRequest(_)
    | ListingLimitExceeded(_) -> Completed
  }
}

/// What an HTTP status says when no JSON-RPC error came with it. A server
/// error says that the exchange went wrong, not when: a gateway answers 504
/// while the server still works. The three named statuses, and every other
/// status, refuse the request itself.
fn status_evidence(status: Int) -> Evidence {
  case status {
    501 | 503 | 505 -> Completed
    _ if status >= 500 -> MaybeSent
    _ -> Completed
  }
}

/// Whether sending the same request again through the same client is safe and
/// may succeed: for a failed connection, too many pending calls, and HTTP 429
/// and 503; for a lost connection or a timeout when nothing was sent or the
/// operation is idempotent; and for another HTTP server error whose `evidence`
/// is `MaybeSent`, such as a gateway's 504, when the operation is idempotent.
/// Never after `Cancelled`, `DeadlinePassed` or `ClientClosed`, because the
/// client value itself has ended, nor after
/// `Refused`, because the client's own side refuses the request, so a loop that
/// asks this stops there. It does not wait or count: the pause and the number
/// of attempts are yours.
///
/// The stop of a `Lent` HTTP Gun client stays retryable, because Relay cannot
/// tell it from a restart by its supervisor.
pub fn is_retryable(error: Error, idempotent idempotent: Bool) -> Bool {
  let unless_received = fn(evidence) {
    case evidence {
      NotSent -> True
      MaybeSent -> idempotent
      Completed -> False
    }
  }
  // Every reason is named, so that a new one has to be decided here.
  case error.reason {
    TimedOut(evidence) | ConnectionClosed(evidence) -> unless_received(evidence)
    ConnectFailed | TooManyPendingCalls(_) -> True
    HttpStatus(429, _) | HttpStatus(503, _) -> True
    HttpStatus(status, _) -> unless_received(status_evidence(status))
    Cancelled(_)
    | DeadlinePassed(_)
    | ClientClosed(_)
    | Refused
    | InvalidConfig(_)
    | ResponseTooLarge(_)
    | RpcError(..)
    | MalformedResponse(_)
    | UnsupportedVersion(_)
    | UnsupportedInputRequest(_)
    | InvalidArguments(_)
    | InvalidInputResponses
    | ListingLimitExceeded(_) -> False
  }
}

/// A stable identifier for logs and stored records, such as
/// `"timed_out.maybe_sent"`.
pub fn name(error: Error) -> String {
  let evidence_name = fn(evidence) {
    case evidence {
      NotSent -> "not_sent"
      MaybeSent -> "maybe_sent"
      Completed -> "completed"
    }
  }
  case error.reason {
    InvalidConfig(_) -> "invalid_config"
    ConnectFailed -> "connect_failed"
    Refused -> "refused"
    TimedOut(evidence) -> "timed_out." <> evidence_name(evidence)
    DeadlinePassed(evidence) -> "deadline_passed." <> evidence_name(evidence)
    Cancelled(evidence) -> "cancelled." <> evidence_name(evidence)
    ConnectionClosed(evidence) ->
      "connection_closed." <> evidence_name(evidence)
    ClientClosed(evidence) -> "client_closed." <> evidence_name(evidence)
    ResponseTooLarge(_) -> "response_too_large"
    TooManyPendingCalls(_) -> "too_many_pending_calls"
    HttpStatus(status, _) -> "http_status." <> int.to_string(status)
    RpcError(code, ..) -> "rpc_error." <> int.to_string(code)
    MalformedResponse(_) -> "malformed_response"
    UnsupportedVersion(_) -> "unsupported_version"
    UnsupportedInputRequest(_) -> "unsupported_input_request"
    InvalidArguments(_) -> "invalid_arguments"
    InvalidInputResponses -> "invalid_input_responses"
    ListingLimitExceeded(_) -> "listing_limit_exceeded"
  }
}

/// A one-line description for logs.
pub fn describe_error(error: Error) -> String {
  case error.reason {
    InvalidConfig(field) ->
      "invalid Relay client setting: " <> config_field_name(field)
    ConnectFailed -> "the MCP server could not be reached"
    Refused ->
      "the HTTP client's own destination policy or certificate signer refused the request"
    TimedOut(_) -> "the MCP request timed out"
    DeadlinePassed(_) -> "the deadline of the MCP client view has passed"
    Cancelled(_) -> "the MCP request was cancelled"
    ConnectionClosed(_) -> "the connection to the MCP server closed"
    ClientClosed(_) -> "the MCP client is closed"
    ResponseTooLarge(limit) ->
      "the MCP response exceeds " <> int.to_string(limit) <> " bytes"
    TooManyPendingCalls(limit) ->
      "more than " <> int.to_string(limit) <> " calls wait for the stdio server"
    HttpStatus(status, _) ->
      "the MCP server answered HTTP " <> int.to_string(status)
    RpcError(code, message, _) ->
      "the MCP server answered JSON-RPC error "
      <> int.to_string(code)
      <> ": "
      <> message
    MalformedResponse(detail) -> "malformed MCP response: " <> detail
    UnsupportedVersion(supported) ->
      "the MCP server supports "
      <> string.join(supported, ", ")
      <> ", not "
      <> protocol_version
    UnsupportedInputRequest(method) ->
      "the MCP server asked for "
      <> method
      <> ", which this client did not advertise"
    InvalidArguments(detail) -> "invalid tool arguments: " <> detail
    InvalidInputResponses ->
      "input responses must answer every request key with one JSON object"
    ListingLimitExceeded(limit) ->
      "the listing exceeds its limit of " <> int.to_string(limit)
  }
}

fn config_field_name(field: ConfigField) -> String {
  case field {
    Url -> "the URL"
    RequestTimeout -> "the request timeout"
    ConnectTimeout -> "the connect timeout"
    ListenTimeout -> "the listen timeout"
    MaxResponseBytes -> "the response size limit"
    ListingLimits -> "the listing limits"
    CaCertFile -> "the CA certificate file"
    MaxPendingCalls -> "the pending call limit"
    Headers -> "the request headers"
    Environment -> "the stdio child environment"
    ExitGrace -> "the stdio child exit grace"
  }
}

// --- the connection ----------------------------------------------------------

type Outgoing {
  Outgoing(
    body: BitArray,
    id: String,
    method: String,
    name: Option(String),
    /// The `Mcp-Param-*` headers of a call.
    mirrored: List(#(String, String)),
  )
}

type Budget {
  Budget(
    opening_deadline: Int,
    /// The reason when the time is up: it names the limit that comes first.
    expired: fn(Evidence) -> Reason,
    deadlines: List(Deadline),
    tokens: List(Token),
    correlation: Correlation,
    max_bytes: Int,
  )
}

fn carried(budget: Budget) -> Option(String) {
  carrier.sendable(budget.correlation)
}

type Incoming {
  Incoming(status: Int, body: BitArray, www_authenticate: Option(String))
}

type Stream {
  Stream(
    next: fn(Int) -> Result(Option(BitArray), Error),
    close: fn() -> Nil,
    establish: fn() -> Result(Nil, Error),
  )
}

type Peer {
  Peer(
    send: fn(Outgoing, Budget) -> Result(Incoming, Error),
    /// Opens a stream and returns the first frame about it.
    listen: fn(Outgoing, Budget) -> Result(#(BitArray, Stream), Error),
    close: fn() -> Nil,
  )
}

/// A connected client. Copies share the connection; `with_deadline`,
/// `with_cancellation` and `with_correlation` return views of it.
pub opaque type Client {
  Client(
    peer: Peer,
    config: Config,
    deadlines: List(Deadline),
    tokens: List(Token),
    correlation: Option(Correlation),
    idempotency_key: Option(String),
  )
}

fn ms(value: Duration) -> Int {
  duration.to_milliseconds(value)
}

// Rounded up, because a shell's `sleep` need not know fractions.
fn whole_seconds(value: Duration) -> Int {
  case duration.to_seconds_and_nanoseconds(value) {
    #(seconds, 0) -> seconds
    #(seconds, _) -> seconds + 1
  }
}

// An error before any call has no request to join: it carries a fresh
// correlation that no server saw.
fn config_error(field: ConfigField) -> Error {
  Failed(InvalidConfig(field), correlation.unique())
}

fn setup_error(reason: Reason) -> Error {
  Failed(reason, correlation.unique())
}

fn validate(config: Config) -> Result(Config, Error) {
  case Nil {
    _ if config.max_response_bytes <= 0 -> Error(config_error(MaxResponseBytes))
    _ if config.max_listing_pages <= 0 || config.max_listing_items <= 0 ->
      Error(config_error(ListingLimits))
    _ ->
      case ms(config.timeout) > 0, config.target {
        False, _ -> Error(config_error(RequestTimeout))
        True, HttpTarget(endpoint) ->
          validate_endpoint(endpoint) |> result.replace(config)
        True, StdioTarget(command) ->
          validate_command(command) |> result.replace(config)
        True, InProcessTarget(_) -> Ok(config)
      }
  }
}

fn validate_endpoint(endpoint: Endpoint) -> Result(Nil, Error) {
  use Nil <- result.try(case endpoint.http_client {
    Lent(_) -> Ok(Nil)
    Own(connect_timeout, ca_cert_file) -> {
      use Nil <- result.try(positive(connect_timeout, ConnectTimeout))
      case ca_cert_file {
        Some("") -> Error(config_error(CaCertFile))
        Some(_) if !endpoint.secure -> Error(config_error(CaCertFile))
        _ -> Ok(Nil)
      }
    }
  })
  positive(endpoint.listen_timeout, ListenTimeout)
}

fn positive(time: Duration, field: ConfigField) -> Result(Nil, Error) {
  case ms(time) > 0 {
    True -> Ok(Nil)
    False -> Error(config_error(field))
  }
}

fn validate_command(command: Command) -> Result(Nil, Error) {
  use Nil <- result.try(positive(command.connect_timeout, ConnectTimeout))
  // A negative duration of less than a second has -1 here. `duration.compare`
  // ignores the sign.
  let #(grace_seconds, _) =
    duration.to_seconds_and_nanoseconds(command.exit_grace)
  case valid_environment(command.environment()) {
    False -> Error(config_error(Environment))
    True if command.max_pending_calls <= 0 ->
      Error(config_error(MaxPendingCalls))
    True if grace_seconds < 0 -> Error(config_error(ExitGrace))
    True -> Ok(Nil)
  }
}

fn valid_environment(variables: List(#(String, String))) -> Bool {
  list.all(variables, fn(variable) {
    let #(name, value) = variable
    name != ""
    && !string.contains(name, "=")
    && !string.contains(name, "\u{0000}")
    && !string.contains(value, "\u{0000}")
  })
}

/// Validates the configuration and connects: starts the HTTP client, the
/// stdio child or the in-process runtime. The connection is linked to the
/// calling process: when that process crashes or is killed, the client is
/// closed. When that process returns, an HTTP client is closed too, and a stdio
/// or in-process client goes on until `close`. A client on a `Lent` HTTP
/// Gun client is not linked.
pub fn connect(config: Config) -> Result(Client, Error) {
  use config <- result.try(validate(config))
  use peer <- result.try(case config.target {
    HttpTarget(endpoint) -> http_peer(config, endpoint)
    StdioTarget(command) -> stdio_peer(config, command)
    InProcessTarget(open) ->
      open(config.max_response_bytes)
      |> result.replace_error(setup_error(ConnectFailed))
  })
  // A caller's HTTP Gun view may carry a correlation; Relay's telemetry
  // copies it unless a Relay view sets its own.
  let correlation = case config.target {
    HttpTarget(Endpoint(http_client: Lent(gun), ..)) ->
      http_gun.correlation(gun)
    _ -> None
  }
  Ok(Client(peer, config, [], [], correlation, None))
}

/// Closes the connection and every request and stream on it, without
/// waiting for them. They fail with `ClientClosed`, and so does every later
/// call: with `NotSent` when nothing was sent, as during HTTP header
/// acquisition, and with `MaybeSent` once the request was dispatched; an
/// acknowledged stdio or in-process stream says `Completed`.
///
/// - Over HTTP its connection closes, which cancels it on the server.
/// - Over stdio the input of the child ends. The child may run for up to about
///   13 seconds more, or longer with a longer `with_exit_grace`, so a new client
///   can overlap with the old child. `close` does not wait for the child. It
///   returns when the child's launcher was told, which takes a few milliseconds,
///   or up to about five seconds when the system can start no program.
/// - In process its handler is cancelled and keeps the runtime's cancellation
///   grace.
///
/// A `Lent` HTTP Gun client is not stopped, and `close`
/// ends nothing on it: calls in flight run until they end, and later calls are
/// still sent. End them with `with_cancellation`.
pub fn close(client: Client) -> Nil {
  client.peer.close()
}

/// A view whose operations all end by `deadline`, a budget shared across
/// calls; the client's timeout still applies when it is shorter. Once the
/// deadline has passed, every call through the view fails with
/// `DeadlinePassed`. Of several deadlines on one view the earliest applies, so
/// a library that adds its own never extends the application's.
pub fn with_deadline(client: Client, deadline: Deadline) -> Client {
  Client(..client, deadlines: [deadline, ..client.deadlines])
}

/// A view whose operations end when `token` is cancelled. A cancelled HTTP
/// call closes its connection, which cancels it on the server; a stdio call
/// sends `notifications/cancelled`. The view keeps the tokens it already has,
/// and any of them ends its operations.
pub fn with_cancellation(client: Client, token: Token) -> Client {
  Client(..client, tokens: [token, ..client.tokens])
}

/// A view whose operations carry this correlation in Relay's and HTTP
/// Gun's telemetry, and send it to the server, which tags the request's
/// events with it and hands it to the tool handler (`tool.correlation`).
/// Without a view correlation, each request mints a fresh one and uses it
/// the same way, so a `[relay, client, call]` event always shares its
/// correlation with the server's events. A correlation that is not visible
/// ASCII stays local: the server mints its own.
pub fn with_correlation(client: Client, correlation: Correlation) -> Client {
  Client(..client, correlation: Some(correlation))
}

/// A view whose requests carry `key` as their idempotency key, in `_meta`
/// under `io.github.gleam-dream/idempotency-key`; the handler reads it with
/// `relay/tool.idempotency_key`. Sending the same key again is your promise
/// that the request is the same one, so a server can answer a retry
/// without doing the work twice.
///
/// Use one view for one logical request and its retries, with a key unique
/// to that request, such as an order id: every request through the view
/// carries the key. A key must be 1 to 128 visible ASCII characters (`!` to
/// `~`); otherwise each request fails with `InvalidArguments` before it is
/// sent.
pub fn with_idempotency_key(client: Client, key: String) -> Client {
  Client(..client, idempotency_key: Some(key))
}

// A view without a correlation gets a fresh one per request, so the
// client's events and the server's always share one.
fn call_correlation(client: Client) -> #(Client, Correlation) {
  case client.correlation {
    Some(found) -> #(client, found)
    None -> {
      let minted = correlation.unique()
      #(Client(..client, correlation: Some(minted)), minted)
    }
  }
}

fn check_idempotency_key(
  client: Client,
  call: Correlation,
) -> Result(Nil, Error) {
  case client.idempotency_key {
    None -> Ok(Nil)
    Some(key) ->
      case carrier.valid(key) {
        True -> Ok(Nil)
        False ->
          Error(Failed(
            InvalidArguments(
              "the idempotency key must be 1 to 128 visible ASCII characters",
            ),
            call,
          ))
      }
  }
}

fn budget(client: Client, call: Correlation) -> Budget {
  let #(remaining, expired) =
    first_limit(client.config.timeout, client.deadlines)
  Budget(
    opening_deadline: monotonic_ms() + remaining,
    expired: expired,
    deadlines: client.deadlines,
    tokens: client.tokens,
    correlation: call,
    max_bytes: client.config.max_response_bytes,
  )
}

// The milliseconds until the first of the two limits, and its reason. On a tie
// it is the deadline: no later call through the view can succeed.
fn first_limit(
  timeout: Duration,
  deadlines: List(Deadline),
) -> #(Int, fn(Evidence) -> Reason) {
  let timeout = ms(timeout)
  case ms_until_first(deadlines) {
    Ok(left) if left <= timeout -> #(left, DeadlinePassed)
    _ -> #(timeout, TimedOut)
  }
}

fn ms_until_first(deadlines: List(Deadline)) -> Result(Int, Nil) {
  list.map(deadlines, fn(at) { ms(deadline.remaining(at)) })
  |> list.reduce(int.min)
}

fn remaining_ms(budget: Budget) -> Int {
  int.max(0, budget.opening_deadline - monotonic_ms())
}

// --- HTTP --------------------------------------------------------------------

fn http_peer(config: Config, endpoint: Endpoint) -> Result(Peer, Error) {
  let Endpoint(secure:, host:, port:, path:, listen_timeout:, ..) = endpoint
  let entry = case string.contains(host, ":") {
    True -> "[" <> host <> "]:" <> int.to_string(port)
    False -> host <> ":" <> int.to_string(port)
  }
  let plaintext = case endpoint.headers, endpoint.plaintext_headers, secure {
    Some(_), False, False -> destination.PlaintextToLoopbackOnly
    _, _, _ -> destination.AllowPlaintext
  }
  let policy =
    destination.default()
    |> destination.allow_loopback
    |> destination.allow_private
    |> destination.only_hosts([entry])
    |> destination.with_plaintext(plaintext)
  use #(gun, lifetime) <- result.try(case endpoint.http_client {
    Lent(gun) -> Ok(#(http_gun.with_destination(gun, policy), None))
    Own(connect_timeout, ca_cert_file) -> {
      let settings =
        gun_config.default()
        |> gun_config.with_destination(policy)
        |> gun_config.with_connect_timeout(connect_timeout)
        // `close` cancels in-flight calls instead of draining them: stopping
        // closes each open response's connection at once, which is how MCP
        // cancels a request over Streamable HTTP.
        |> gun_config.with_shutdown_timeout(duration.milliseconds(0))
      let settings = case ca_cert_file {
        Some(path) -> gun_config.with_trust(settings, gun_config.CustomCa(path))
        None -> settings
      }
      let settings = case config.label {
        Some(label) -> gun_config.with_label(settings, label)
        None -> settings
      }
      case http_owner.start_peer(settings) {
        Ok(#(gun, pid)) -> Ok(#(gun, Some(pid)))
        Error(http_gun.InvalidConfig(_)) -> Error(config_error(Url))
        Error(_) -> Error(setup_error(ConnectFailed))
      }
    }
  })
  let owned = lifetime != None
  let scheme = case secure {
    True -> http.Https
    False -> http.Http
  }
  let acquire = fn(budget: Budget) {
    let headers = option.unwrap(endpoint.headers, fn() { [] })
    http_owner.acquire(
      headers,
      budget.opening_deadline,
      budget.tokens,
      lifetime,
    )
    |> result.map_error(fn(failure) {
      Failed(owner_reason(failure, NotSent, budget), budget.correlation)
    })
  }
  let build = fn(
    out: Outgoing,
    accept: String,
    budget: Budget,
    extra: List(#(String, String)),
  ) {
    let base =
      request.new()
      |> request.set_method(http.Post)
      |> request.set_scheme(scheme)
      |> request.set_host(host)
      |> request.set_port(port)
      |> request.set_path(path)
      |> request.set_body(out.body)
      |> request.set_header("content-type", "application/json")
      |> request.set_header("accept", accept)
      |> request.set_header("mcp-protocol-version", protocol_version)
      |> request.set_header("mcp-method", out.method)
    let base = case out.name {
      Some(name) ->
        request.set_header(base, "mcp-name", header_value.encode(name))
      None -> base
    }
    let base =
      list.fold(out.mirrored, base, fn(req, header) {
        request.set_header(req, header.0, header.1)
      })
    let base = case carried(budget) {
      Some(text) -> request.set_header(base, carrier.header, text)
      None -> base
    }
    list.fold(extra, base, fn(req, header) {
      request.set_header(req, string.lowercase(header.0), header.1)
    })
  }
  let view = fn(budget: Budget, timeout: Duration) {
    let view = http_gun.with_timeout(gun, timeout)
    let view = list.fold(budget.deadlines, view, http_gun.with_deadline)
    list.fold(budget.tokens, view, http_gun.with_cancellation)
    |> http_gun.with_correlation(budget.correlation)
  }
  Ok(Peer(
    send: fn(out, budget) {
      use #(headers, owner) <- result.try(acquire(budget))
      // An ordinary call lasts no longer than its request budget; the
      // listen timeout bounds only an established listen stream. Within that
      // budget a tool may work in silence, so silence ends no call. It does end
      // a stream, which has no other sign of a lost connection.
      let client =
        view(budget, duration.milliseconds(remaining_ms(budget)))
        |> http_gun.with_idle_timeout(gun_config.Infinity)
        |> http_gun.with_body_limit(budget.max_bytes)
        |> http_gun.with_cancellation(http_owner.token(owner))
      let outcome =
        http_gun.with_response(
          client,
          build(out, "application/json, text/event-stream", budget, headers),
          gun_failure(_, budget),
          fn(response) {
            let answer = case
              response.status,
              is_event_stream(response.headers)
            {
              200, True -> stream_response(response.body, <<>>, budget)
              _, _ ->
                body.collect(response.body, budget.max_bytes)
                |> result.map(fn(collected) { collected.bytes })
                |> result.map_error(gun_failure(_, budget))
            }
            use bytes <- result.map(answer)
            Incoming(response.status, bytes, www_authenticate(response.headers))
          },
        )
      let stopped = http_owner.finish(owner)
      result.map_error(outcome, owned_failure(_, stopped, owned, budget))
    },
    listen: fn(out, budget) {
      use #(headers, owner) <- result.try(acquire(budget))
      let client =
        view(budget, listen_timeout)
        |> http_gun.with_cancellation(http_owner.token(owner))
      case
        http_gun.open(client, build(out, "text/event-stream", budget, headers))
      {
        Error(failure) ->
          Error(owned_failure(
            gun_failure(failure, budget),
            http_owner.finish(owner),
            owned,
            budget,
          ))
        Ok(response) ->
          case response.status {
            200 ->
              owned_stream(
                sse_stream(response.body, budget),
                owner,
                owned,
                budget,
              )
              |> first_event(budget)
            status -> {
              let collected = body.collect(response.body, budget.max_bytes)
              body.close(response.body)
              let stopped = http_owner.finish(owner)
              case collected {
                Ok(collected) ->
                  Error(status_error(
                    Incoming(
                      status,
                      collected.bytes,
                      www_authenticate(response.headers),
                    ),
                    budget.correlation,
                  ))
                Error(failure) ->
                  Error(owned_failure(
                    gun_failure(failure, budget),
                    stopped,
                    owned,
                    budget,
                  ))
              }
            }
          }
      }
    },
    close: fn() {
      let _ = option.map(lifetime, http_owner.close_peer)
      Nil
    },
  ))
}

// Why the owner of a request ended it.
fn owner_reason(
  failure: http_owner.Failure,
  evidence: Evidence,
  budget: Budget,
) -> Reason {
  case failure {
    http_owner.OpeningExpired -> budget.expired(evidence)
    http_owner.Cancelled -> Cancelled(evidence)
    http_owner.PeerClosed -> ClientClosed(evidence)
    http_owner.HeadersFailed -> InvalidConfig(Headers)
  }
}

// HTTP Gun reports that a request was cancelled or that its client stopped. When
// the owner had a cause to end the request, that is the reason.
fn owned_failure(
  error: Error,
  stopped: Option(http_owner.Failure),
  owned: Bool,
  budget: Budget,
) -> Error {
  let reason = case error.reason, stopped {
    Cancelled(evidence), Some(failure)
    | ClientClosed(evidence), Some(failure)
    -> owner_reason(failure, evidence, budget)
    // The application's supervisor can start its HTTP Gun client again.
    ClientClosed(evidence), None if !owned -> ConnectionClosed(evidence)
    reason, _ -> reason
  }
  Failed(reason, error.correlation)
}

// Waits for the first event of a new stream, and closes it without one.
fn first_event(
  stream: Stream,
  budget: Budget,
) -> Result(#(BitArray, Stream), Error) {
  case stream.next(remaining_ms(budget)) {
    Ok(Some(frame)) -> Ok(#(frame, stream))
    Ok(None) -> {
      stream.close()
      Error(Failed(budget.expired(MaybeSent), budget.correlation))
    }
    Error(error) -> {
      stream.close()
      Error(error)
    }
  }
}

fn owned_stream(
  stream: Stream,
  owner: http_owner.Owner,
  owned: Bool,
  budget: Budget,
) -> Stream {
  Stream(
    next: fn(wait) {
      case stream.next(wait) {
        Ok(event) -> Ok(event)
        Error(error) -> {
          stream.close()
          Error(owned_failure(error, http_owner.finish(owner), owned, budget))
        }
      }
    },
    close: fn() {
      stream.close()
      let _ = http_owner.finish(owner)
      Nil
    },
    establish: fn() {
      http_owner.establish(owner)
      |> result.map_error(fn(failure) {
        Failed(owner_reason(failure, MaybeSent, budget), budget.correlation)
      })
    },
  )
}

fn www_authenticate(headers: List(#(String, String))) -> Option(String) {
  list.key_find(headers, "www-authenticate") |> option.from_result
}

fn gun_failure(failure: gun_error.Failure, budget: Budget) -> Error {
  let call = budget.correlation
  let evidence = case gun_error.evidence(failure) {
    gun_error.NotSent -> NotSent
    gun_error.MaybeSent -> MaybeSent
  }
  use <- option.lazy_unwrap(request_too_large(failure, call))
  let reason = case gun_error.kind(failure), gun_error.reason(failure) {
    // The HTTP Gun client stopped before the request or during it.
    _, gun_error.ClientClosed | _, gun_error.Closed -> ClientClosed(evidence)
    // A deadline of the view or of a lent client.
    _, gun_error.DeadlineExceeded -> DeadlinePassed(evidence)
    gun_error.InvalidInput, _ -> InvalidConfig(Headers)
    gun_error.Refused, _ -> Refused
    // The request or listen timeout, or HTTP Gun's connect or idle timeout.
    gun_error.TimedOut, _ -> TimedOut(evidence)
    // The caller's own HTTP Gun client can have a smaller limit than Relay's.
    _, gun_error.LimitExceeded(gun_error.ResponseBodyBytes, limit:, ..) ->
      ResponseTooLarge(limit)
    gun_error.TooLarge, _ -> ResponseTooLarge(budget.max_bytes)
    gun_error.CancelledLocally, _ -> Cancelled(evidence)
    gun_error.Network, _ if evidence == NotSent -> ConnectFailed
    gun_error.Network, _
    | gun_error.Unavailable, _
    | gun_error.Misuse, _
    | gun_error.Playback, _
    -> ConnectionClosed(evidence)
  }
  Failed(reason, call)
}

// HTTP Gun refuses a request over its limits before it connects.
fn request_too_large(
  failure: gun_error.Failure,
  call: Correlation,
) -> Option(Error) {
  case gun_error.reason(failure) {
    gun_error.LimitExceeded(gun_error.RequestBodyBytes, ..) ->
      Some(Failed(InvalidArguments(gun_error.describe(failure)), call))
    gun_error.LimitExceeded(gun_error.RequestHeaderBytes, ..)
    | gun_error.LimitExceeded(gun_error.RequestHeaderCount, ..) ->
      Some(Failed(InvalidConfig(Headers), call))
    _ -> None
  }
}

fn is_event_stream(headers: List(#(String, String))) -> Bool {
  case list.key_find(headers, "content-type") {
    Ok(value) ->
      string.starts_with(
        string.lowercase(string.trim(value)),
        "text/event-stream",
      )
    Error(Nil) -> False
  }
}

// Reads a request-scoped event stream up to the JSON-RPC response and
// returns that frame. Notifications that precede it, such as
// `notifications/progress`, are skipped. The caller closes the stream, so a
// server that keeps it open after the response does not hold the call.
fn stream_response(
  stream: body.Body,
  pending: BitArray,
  budget: Budget,
) -> Result(BitArray, Error) {
  case split_event(pending) {
    Some(#(event, rest)) ->
      case event_data(event) {
        Some(data) ->
          case is_notification(data) {
            True -> stream_response(stream, rest, budget)
            False -> Ok(data)
          }
        None -> stream_response(stream, rest, budget)
      }
    None -> {
      use pending <- result.try(read_to_blank_line(
        stream,
        pending,
        line_end(pending),
        budget,
      ))
      stream_response(stream, pending, budget)
    }
  }
}

// Where a scan for the blank line that ends an event stands.
type LineEnd {
  AtText
  AfterNewline
  AfterNewlineReturn
}

// Appends chunks to `pending` until one completes a blank line, scanning
// each chunk once, so a large event costs time linear in its size. The bit
// array syntax matters: `bit_array.append` copies all of `pending` each time.
fn read_to_blank_line(
  stream: body.Body,
  pending: BitArray,
  at: LineEnd,
  budget: Budget,
) -> Result(BitArray, Error) {
  case body.next(stream) {
    Ok(body.Chunk(chunk)) -> {
      let pending = <<pending:bits, chunk:bits>>
      case blank_line(chunk, at) {
        Ok(Nil) -> Ok(pending)
        Error(at) -> read_to_blank_line(stream, pending, at, budget)
      }
    }
    Ok(body.End(_)) ->
      Error(Failed(ConnectionClosed(MaybeSent), budget.correlation))
    Error(failure) -> Error(gun_failure(failure, budget))
  }
}

// Where a scan of the bytes after `pending` starts: bytes left over from a
// chunk that held an earlier event may already end in a newline.
fn line_end(pending: BitArray) -> LineEnd {
  case blank_line(pending, AtText) {
    Error(at) -> at
    // `pending` holds no complete event, so it holds no blank line.
    Ok(Nil) -> AtText
  }
}

// `Ok` when `chunk` completes a blank line (`\n\n` or `\n\r\n`), else where
// the scan stands at its end.
fn blank_line(chunk: BitArray, at: LineEnd) -> Result(Nil, LineEnd) {
  case chunk, at {
    <<>>, _ -> Error(at)
    <<"\n", _:bits>>, AfterNewline | <<"\n", _:bits>>, AfterNewlineReturn ->
      Ok(Nil)
    <<"\n", rest:bits>>, AtText -> blank_line(rest, AfterNewline)
    <<"\r", rest:bits>>, AfterNewline -> blank_line(rest, AfterNewlineReturn)
    <<_, rest:bits>>, _ -> blank_line(rest, AtText)
    _, _ -> Error(at)
  }
}

// A frame with a `method` is a notification on a response stream; the
// response itself has none.
fn is_notification(frame: BitArray) -> Bool {
  bit_array.to_string(frame)
  |> result.try(fn(text) {
    json.parse(text, decode.at(["method"], decode.string))
    |> result.replace_error(Nil)
  })
  |> result.is_ok
}

// Server-sent events: blank-line separated, `data:` lines joined, comments
// and other fields ignored. One `next` call waits until a single deadline: a
// chunk that completes no data event (a keepalive comment, or part of an
// event) does not end the wait, so `Ok(None)` means only that no event
// arrived within the requested wait. The buffer also keeps what an end of the
// response would prove: only an event shows that the server took the request up.
fn sse_stream(stream: body.Body, budget: Budget) -> Stream {
  let buffer = process.new_subject()
  process.send(buffer, #(<<>>, MaybeSent))
  Stream(
    establish: fn() { Ok(Nil) },
    next: fn(wait_ms) {
      let assert Ok(#(pending, at_end)) = process.receive(buffer, 0)
      let deadline = monotonic_ms() + wait_ms
      let #(event, rest, outcome) =
        next_event(stream, pending, at_end, deadline, budget)
      let at_end = case event {
        Some(_) -> Completed
        None -> at_end
      }
      process.send(buffer, #(rest, at_end))
      case outcome {
        Error(error) -> Error(error)
        Ok(Nil) -> Ok(event)
      }
    },
    close: fn() { body.close(stream) },
  )
}

fn next_event(
  stream: body.Body,
  pending: BitArray,
  at_end: Evidence,
  deadline: Int,
  budget: Budget,
) -> #(Option(BitArray), BitArray, Result(Nil, Error)) {
  let too_large = #(
    None,
    <<>>,
    Error(Failed(ResponseTooLarge(budget.max_bytes), budget.correlation)),
  )
  case split_event(pending) {
    Some(#(event, rest)) ->
      case string.byte_size(event) > budget.max_bytes, event_data(event) {
        True, _ -> too_large
        False, Some(data) -> #(Some(data), rest, Ok(Nil))
        False, None -> next_event(stream, rest, at_end, deadline, budget)
      }
    None ->
      case bit_array.byte_size(pending) > budget.max_bytes {
        True -> too_large
        False ->
          case
            body.next_within(
              stream,
              duration.milliseconds(int.max(0, deadline - monotonic_ms())),
            )
          {
            Ok(None) -> #(None, pending, Ok(Nil))
            Ok(Some(body.Chunk(chunk))) ->
              next_event(
                stream,
                <<pending:bits, chunk:bits>>,
                at_end,
                deadline,
                budget,
              )
            Ok(Some(body.End(_))) -> #(
              None,
              pending,
              Error(Failed(ConnectionClosed(at_end), budget.correlation)),
            )
            Error(failure) -> #(
              None,
              pending,
              Error(gun_failure(failure, budget)),
            )
          }
      }
  }
}

fn split_event(pending: BitArray) -> Option(#(String, BitArray)) {
  case bit_array.to_string(pending) {
    Error(Nil) -> None
    Ok(text) -> {
      let text = string.replace(text, "\r\n", "\n")
      case string.split_once(text, "\n\n") {
        Ok(#(event, rest)) -> Some(#(event, bit_array.from_string(rest)))
        Error(Nil) -> None
      }
    }
  }
}

fn event_data(event: String) -> Option(BitArray) {
  let data =
    string.split(event, "\n")
    |> list.filter_map(fn(line) {
      case string.starts_with(line, "data:") {
        True -> {
          let rest = string.drop_start(line, 5)
          Ok(case string.starts_with(rest, " ") {
            True -> string.drop_start(rest, 1)
            False -> rest
          })
        }
        False -> Error(Nil)
      }
    })
  case data {
    [] -> None
    lines -> Some(bit_array.from_string(string.join(lines, "\n")))
  }
}

// --- stdio and in process ----------------------------------------------------

fn stdio_peer(config: Config, command: Command) -> Result(Peer, Error) {
  stdio_client.connect(
    fn() {
      let #(executable, arguments) = command.program()
      stdio_client.Command(
        executable:,
        arguments:,
        environment: command.environment(),
        exit_grace: whole_seconds(command.exit_grace),
      )
    },
    timeout_ms: ms(command.connect_timeout),
    max_frame_bytes: config.max_response_bytes,
    max_pending: command.max_pending_calls,
    // Observers are application code, so they must not run in the owner.
    rejected: fn(detail) {
      let meta = telemetry.ClientOutputRejectedMeta(detail, config.label)
      let _ = process.spawn_unlinked(fn() { emit.client_output_rejected(meta) })
      Nil
    },
  )
  |> result.map(owned_peer(_, fn(out: Outgoing) { out.id }))
  |> result.replace_error(setup_error(ConnectFailed))
}

// A peer whose exchanges one process of Relay owns. `key` names a new exchange.
fn owned_peer(
  owner: exchanges.Owner(key, input),
  key: fn(Outgoing) -> key,
) -> Peer {
  Peer(
    send: fn(out, budget) {
      exchanges.call(
        owner,
        key(out),
        out.body,
        until: budget.opening_deadline,
        tokens: budget.tokens,
      )
      |> result.map(fn(frame) { Incoming(200, frame, None) })
      |> result.map_error(exchange_failure(_, budget))
    },
    listen: fn(out, budget) {
      let key = key(out)
      exchanges.listen(
        owner,
        key,
        out.body,
        until: budget.opening_deadline,
        lifetime: ms_until_first(budget.deadlines)
          |> result.map(fn(left) { monotonic_ms() + left })
          |> option.from_result,
        tokens: budget.tokens,
      )
      |> result.map(fn(first) {
        #(
          first,
          exchange_stream(owner, key, Budget(..budget, expired: DeadlinePassed)),
        )
      })
      |> result.map_error(exchange_failure(_, budget))
    },
    close: fn() { exchanges.close(owner) },
  )
}

// The owner ends the stream at the view's deadline and after every failure.
fn exchange_stream(
  owner: exchanges.Owner(key, input),
  key: key,
  budget: Budget,
) -> Stream {
  Stream(
    establish: fn() { Ok(Nil) },
    next: fn(wait_ms) {
      exchanges.next(
        owner,
        key,
        until: monotonic_ms() + wait_ms,
        tokens: budget.tokens,
      )
      |> result.map_error(exchange_failure(_, budget))
    },
    close: fn() { exchanges.give_up(owner, key) },
  )
}

fn exchange_failure(failure: exchanges.Failure, budget: Budget) -> Error {
  let ended = fn(cause, evidence) {
    case cause {
      exchanges.OutOfTime -> budget.expired(evidence)
      exchanges.GivenUp -> Cancelled(evidence)
      // A peer that broke the protocol was closed.
      exchanges.Closed | exchanges.Violated(_) -> ClientClosed(evidence)
    }
  }
  let reason = case failure {
    exchanges.Unsent(cause) -> ended(cause, NotSent)
    exchanges.Ended(exchanges.Violated(detail)) -> MalformedResponse(detail)
    exchanges.Ended(cause) -> ended(cause, MaybeSent)
    exchanges.Refused(exchanges.TooLarge) ->
      InvalidArguments("the request exceeds the server's frame limits")
    exchanges.Refused(exchanges.Busy(limit)) -> TooManyPendingCalls(limit)
    exchanges.StreamEnded -> ConnectionClosed(Completed)
    exchanges.StreamLost -> ClientClosed(Completed)
  }
  Failed(reason, budget.correlation)
}

fn in_process_peer(
  srv: Server(context),
  context: context,
  max_frame_bytes: Int,
) -> Result(Peer, Nil) {
  // The client alone limits a call and tells the runtime when it ends, so the
  // runtime's own timer must never come first.
  let config =
    runtime.config()
    |> runtime.with_max_frame_bytes(max_frame_bytes)
    |> runtime.with_invocation_timeout(duration.milliseconds(wait.longest_ms))
  exchanges.start(max_waiting: None, timeout_ms: 5000, open: fn(output) {
    let sink = fn(event) {
      process.send(output, Produced(event))
      Ok(Nil)
    }
    use rt <- result.try(
      runtime.start(srv, config, sink) |> result.replace_error(Nil),
    )
    use pid <- result.map(runtime.pid(rt))
    exchanges.Link(
      peer: pid,
      // The correlation travels in the frame's `_meta`, as on stdio, so the
      // in-process server accepts exactly what a wire server would.
      write: fn(exchange, frame) {
        runtime.offer(rt, exchange, context, frame, refused: fn(error) {
          process.send(output, NotAdmitted(exchange, error))
        })
      },
      cancel: runtime.exchange_closed(rt, _),
      // Cancels every invocation without waiting for the handlers: the
      // runtime stops itself once each has returned or its grace has ended.
      close: fn() {
        runtime.close(rt)
        let _ = process.spawn_unlinked(fn() { runtime.stop(rt) })
        Nil
      },
      violated: fn(_) { Nil },
      reader: runtime_reader(),
    )
  })
  |> result.map(owned_peer(_, fn(_) { reducer.new_exchange_id() }))
}

/// What an in-process runtime tells the owner of its exchanges.
type FromRuntime {
  Produced(runtime.Output)
  NotAdmitted(ExchangeId, runtime.FrameError)
}

fn runtime_reader() -> exchanges.Reader(ExchangeId, FromRuntime) {
  exchanges.Reader(fn(output) {
    let events = case output {
      Produced(runtime.OutputWrite(exchange, frame)) ->
        case v2026.is_response_frame(frame) {
          True -> [exchanges.Answer(exchange, frame)]
          False -> [exchanges.Notification(exchange, frame)]
        }
      NotAdmitted(exchange, runtime.TooManyLiveExchanges(limit: limit, ..)) -> [
        exchanges.Rejected(exchange, exchanges.Busy(limit)),
      ]
      NotAdmitted(exchange, runtime.FrameTooLarge(..))
      | NotAdmitted(exchange, runtime.FrameTooDeep(..)) -> [
        exchanges.Rejected(exchange, exchanges.TooLarge),
      ]
      // An exchange closes after its answer, or because this client ended it.
      // A runtime refuses as stopped only once this client closed it.
      Produced(runtime.OutputClose(_))
      | NotAdmitted(_, runtime.RuntimeStopped) -> []
    }
    #(events, runtime_reader())
  })
}

@external(erlang, "relay_ffi", "monotonic_time_ms")
fn monotonic_ms() -> Int

// --- requests ----------------------------------------------------------------

@external(erlang, "relay_ffi", "unique_integer")
fn unique_integer() -> Int

fn new_id() -> String {
  "relay-" <> int.to_string(unique_integer())
}

fn input_capabilities(methods: List(tool.InputMethod)) -> json.Json {
  json.object(
    list.flatten([
      case list.contains(methods, tool.Elicitation) {
        True -> [#("elicitation", json.object([]))]
        False -> []
      },
      case list.contains(methods, tool.Sampling) {
        True -> [#("sampling", json.object([]))]
        False -> []
      },
      case list.contains(methods, tool.Roots) {
        True -> [#("roots", json.object([]))]
        False -> []
      },
    ]),
  )
}

fn envelope(
  client: Client,
  id: String,
  method: String,
  params: List(#(String, json.Json)),
) -> BitArray {
  let meta =
    json.object([
      #(
        "io.modelcontextprotocol/protocolVersion",
        json.string(protocol_version),
      ),
      #(
        "io.modelcontextprotocol/clientCapabilities",
        input_capabilities(client.config.input_methods),
      ),
      ..list.append(
        case option.then(client.correlation, carrier.sendable) {
          Some(text) -> [#(carrier.meta_key, json.string(text))]
          None -> []
        },
        case client.idempotency_key {
          Some(key) -> [#(carrier.idempotency_meta_key, json.string(key))]
          None -> []
        },
      )
    ])
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", json.string(id)),
    #("method", json.string(method)),
    #("params", json.object([#("_meta", meta), ..params])),
  ])
  |> json.to_string
  |> bit_array.from_string
}

type Response {
  Response(result: Dynamic, body: BitArray, call: Correlation)
}

fn request(
  client: Client,
  method: String,
  name: Option(String),
  params: List(#(String, json.Json)),
) -> Result(Response, Error) {
  request_mirroring(client, method, name, params, [])
}

fn request_mirroring(
  client: Client,
  method: String,
  name: Option(String),
  params: List(#(String, json.Json)),
  mirrored: List(#(String, String)),
) -> Result(Response, Error) {
  let #(client, call) = call_correlation(client)
  use Nil <- result.try(check_idempotency_key(client, call))
  let id = new_id()
  let started = monotonic_ms()
  let budget = budget(client, call)
  let outcome =
    client.peer.send(
      Outgoing(envelope(client, id, method, params), id, method, name, mirrored),
      budget,
    )
    |> result.try(interpret(_, id, call))
  let call_outcome = case outcome {
    Error(_) -> telemetry.CallFailed
    Ok(response) ->
      case method {
        "tools/call" -> tool_call_outcome(response.result)
        _ -> telemetry.CallCompleted
      }
  }
  emit.client_call(
    int.max(0, monotonic_ms() - started),
    telemetry.ClientCallMeta(
      method: method,
      tool: case method {
        "tools/call" -> name
        _ -> None
      },
      outcome: call_outcome,
      correlation: call,
      client: client.config.label,
    ),
  )
  outcome
}

fn tool_call_outcome(result: Dynamic) -> telemetry.CallOutcome {
  case
    decode.run(result, decode.at(["resultType"], decode.string)),
    decode.run(result, decode.at(["isError"], decode.bool))
  {
    Ok("input_required"), _ -> telemetry.CallInputRequired
    _, Ok(True) -> telemetry.CallToolFailed
    _, _ -> telemetry.CallCompleted
  }
}

fn interpret(
  incoming: Incoming,
  id: String,
  call: Correlation,
) -> Result(Response, Error) {
  let parsed =
    bit_array.to_string(incoming.body)
    |> result.try(fn(text) {
      json.parse(text, decode.dynamic) |> result.replace_error(Nil)
    })
  case parsed {
    Error(Nil) -> Error(status_error(incoming, call))
    Ok(message) ->
      case
        decode.run(message, decode.at(["jsonrpc"], decode.string)),
        decode.run(message, decode.at(["id"], decode.string))
      {
        Ok("2.0"), Ok(found) if found == id ->
          case
            decode.run(message, decode.at(["error"], rpc_error_decoder(call)))
          {
            Ok(error) -> Error(error)
            Error(_) ->
              case
                incoming.status,
                decode.run(message, decode.at(["result"], decode.dynamic))
              {
                200, Ok(result) -> Ok(Response(result, incoming.body, call))
                200, Error(_) ->
                  Error(Failed(
                    MalformedResponse("the response has no result"),
                    call,
                  ))
                _, _ -> Error(status_error(incoming, call))
              }
          }
        _, _ ->
          case incoming.status {
            200 ->
              Error(Failed(
                MalformedResponse("the response is not correlated"),
                call,
              ))
            _ -> Error(status_error(incoming, call))
          }
      }
  }
}

fn status_error(incoming: Incoming, call: Correlation) -> Error {
  case incoming.status {
    200 ->
      Failed(MalformedResponse("the response was not valid JSON-RPC"), call)
    status ->
      case
        bit_array.to_string(incoming.body)
        |> result.try(fn(text) {
          json.parse(text, decode.at(["error"], rpc_error_decoder(call)))
          |> result.replace_error(Nil)
        })
      {
        Ok(error) -> error
        Error(Nil) ->
          Failed(HttpStatus(status, incoming.www_authenticate), call)
      }
  }
}

fn rpc_error_decoder(call: Correlation) -> Decoder(Error) {
  use code <- decode.field("code", decode.int)
  use message <- decode.field("message", decode.string)
  use data <- decode.optional_field(
    "data",
    None,
    decode.optional(value.decoder()),
  )
  decode.success(Failed(RpcError(code, message, data), call))
}

fn decode_result(response: Response, decoder: Decoder(a)) -> Result(a, Error) {
  decode.run(response.result, decoder)
  |> result.map_error(fn(errors) {
    Failed(
      MalformedResponse(case errors {
        [decode.DecodeError(expected, _, path), ..] ->
          "expected " <> expected <> " at " <> string.join(path, ".")
        [] -> "the result did not match the expected shape"
      }),
      response.call,
    )
  })
}

// An exact value from the response body: numbers keep their digits.
fn exact(
  response: Response,
  path: List(String),
) -> Result(Option(Value), Error) {
  let limits =
    value.default_limits()
    |> value.with_max_bytes(bit_array.byte_size(response.body) + 1)
  case value.parse_bits(response.body, limits) {
    Error(_) ->
      Error(Failed(
        MalformedResponse("the response is not valid JSON"),
        response.call,
      ))
    Ok(root) -> Ok(at(root, path))
  }
}

fn at(found: Value, path: List(String)) -> Option(Value) {
  case path {
    [] -> Some(found)
    [key, ..rest] ->
      case found {
        value.Object(members) ->
          case list.key_find(members, key) {
            Ok(child) -> at(child, rest)
            Error(Nil) -> None
          }
        _ -> None
      }
  }
}

// --- discovery ---------------------------------------------------------------

/// The server's name and version.
pub type ServerInfo {
  ServerInfo(name: String, version: String)
}

/// What `server/discover` returned. `capabilities` is the server's
/// capabilities object; read it with `has_capability` or by pattern. Read
/// fields by label.
pub type Discovery {
  Discovery(
    server_info: Option(ServerInfo),
    supported_versions: List(String),
    capabilities: Value,
    instructions: Option(String),
  )
}

/// Whether the server advertised a top-level capability, such as `"tools"`
/// or `"completions"`.
pub fn has_capability(discovery: Discovery, name: String) -> Bool {
  case discovery.capabilities {
    value.Object(members) -> list.key_find(members, name) |> result.is_ok
    _ -> False
  }
}

/// Asks the server what it supports. Fails with `UnsupportedVersion` when
/// it does not support `2026-07-28`.
pub fn discover(client: Client) -> Result(Discovery, Error) {
  use response <- result.try(request(client, "server/discover", None, []))
  use discovery <- result.try(
    decode_result(response, {
      use supported <- decode.field(
        "supportedVersions",
        decode.list(decode.string),
      )
      use capabilities <- decode.field("capabilities", value.decoder())
      use instructions <- wire.optional_string_field("instructions")
      use server_info <- decode.optional_field(
        "_meta",
        None,
        decode.optional_field(
          "io.modelcontextprotocol/serverInfo",
          None,
          decode.optional({
            use name <- decode.field("name", decode.string)
            use version <- decode.field("version", decode.string)
            decode.success(ServerInfo(name, version))
          }),
          decode.success,
        ),
      )
      decode.success(Discovery(
        server_info,
        supported,
        capabilities,
        instructions,
      ))
    }),
  )
  case list.contains(discovery.supported_versions, protocol_version) {
    True -> Ok(discovery)
    False ->
      Error(Failed(
        UnsupportedVersion(discovery.supported_versions),
        response.call,
      ))
  }
}

// --- tools -------------------------------------------------------------------

/// How a tool call ended, when the server answered it.
pub type ToolResult(output) {
  /// The tool succeeded; `content` holds its content blocks.
  Succeeded(output: output, content: List(ContentBlock))
  /// The tool failed and said why in `content`; nothing went wrong in the
  /// protocol.
  ToolFailed(content: List(ContentBlock), structured: Option(Value))
  /// The tool needs answers first: handle each request and `resume`.
  InputRequired(
    continuation: Continuation(output),
    requests: Dict(String, tool.InputRequest),
  )
}

/// A paused call: its client, arguments and output decoder. The client must
/// stay open until the call ends.
pub opaque type Continuation(output) {
  Continuation(
    client: Client,
    name: String,
    arguments: json.Json,
    mirrored: List(#(String, String)),
    request_state: Option(String),
    keys: List(String),
    decode_output: fn(Option(Value), List(ContentBlock)) ->
      Result(output, String),
  )
}

/// Calls a tool with the definition the server registered: encodes the
/// input with its codec and decodes the structured output.
///
/// Over HTTP, an argument whose property in the definition's input schema
/// declares `x-mcp-header` also travels in its `Mcp-Param-*` header, as the
/// server requires. An annotated integer outside -(2^53 - 1) to 2^53 - 1 is
/// refused with `InvalidArguments`, because MCP allows no header for it. When
/// the definition's schema lacks annotations the server declares, the server
/// refuses the call: take the schema from `list_tools` and use
/// `call_discovered`, or give the definition the whole schema, annotations
/// included, with `tool.with_input_schema`, which replaces the derived one.
/// The client never fetches the schema and retries by itself.
pub fn call(
  client: Client,
  definition: tool.Definition(input, output),
  input: input,
) -> Result(ToolResult(output), Error) {
  let #(client, call) = call_correlation(client)
  case codec.encode(definition.input, input) {
    Error(error) ->
      Error(Failed(InvalidArguments(codec.describe_encode_error(error)), call))
    Ok(arguments) -> {
      use mirrored <- result.try(
        parameter_headers(client, call, fn() {
          parameter_header.encode(definition.info.input_schema, arguments)
        }),
      )
      invoke(
        client,
        definition.info.name,
        wire.value_to_json(arguments),
        mirrored,
        None,
        None,
        output_decoder(definition.output),
      )
    }
  }
}

// Only HTTP sends headers, so only HTTP refuses a call that has no form in them.
fn parameter_headers(
  client: Client,
  call: Correlation,
  headers: fn() -> Result(List(#(String, String)), String),
) -> Result(List(#(String, String)), Error) {
  case client.config.target {
    HttpTarget(..) ->
      headers()
      |> result.map_error(fn(detail) { Failed(InvalidArguments(detail), call) })
    StdioTarget(_) | InProcessTarget(_) -> Ok([])
  }
}

fn output_decoder(
  output: core.Output(output),
) -> fn(Option(Value), List(ContentBlock)) -> Result(output, String) {
  case output {
    core.ContentOnly(from_content, _) -> fn(_, blocks) {
      Ok(from_content(blocks))
    }
    core.Structured(output_codec, _) -> fn(structured, _) {
      case structured {
        None -> Error("the result has no structured content")
        Some(found) ->
          codec.decode(output_codec, found)
          |> result.map_error(fn(error) {
            "the structured content does not match the output codec: "
            <> codec.describe_decode_error(error)
          })
      }
    }
  }
}

/// Calls a tool known from `list_tools` with exact JSON arguments, which
/// must be an object. The output preserves structured-content presence:
/// `None` when absent, `Some(value.Null)` for explicit JSON null, and
/// `Some(value)` for any other structured value. Content blocks are retained
/// in every case, independently of the declaration's output schema.
/// `Mcp-Param-*` headers follow the declaration's input schema, as for `call`.
pub fn call_discovered(
  client: Client,
  declaration: tool.Declaration,
  arguments: Value,
) -> Result(ToolResult(Option(Value)), Error) {
  let #(client, call) = call_correlation(client)
  case arguments {
    value.Object(_) -> {
      use mirrored <- result.try(
        parameter_headers(client, call, fn() {
          use schema <- result.try(read_schema(declaration))
          parameter_header.encode(schema, arguments)
        }),
      )
      invoke(
        client,
        declaration.name,
        wire.value_to_json(arguments),
        mirrored,
        None,
        None,
        fn(structured, _) { Ok(structured) },
      )
    }
    _ ->
      Error(Failed(
        InvalidArguments("tool arguments must be a JSON object"),
        call,
      ))
  }
}

/// Continues a paused call with one JSON object per request key. Further
/// rounds may follow.
pub fn resume(
  continuation: Continuation(output),
  responses: Dict(String, json.Json),
) -> Result(ToolResult(output), Error) {
  let keys = dict.keys(responses)
  let #(client, call) = call_correlation(continuation.client)
  case
    list.length(keys) == list.length(continuation.keys)
    && list.all(keys, list.contains(continuation.keys, _))
    && list.all(dict.values(responses), is_object)
  {
    False -> Error(Failed(InvalidInputResponses, call))
    True ->
      invoke(
        client,
        continuation.name,
        continuation.arguments,
        continuation.mirrored,
        continuation.request_state,
        Some(responses),
        continuation.decode_output,
      )
  }
}

fn is_object(found: json.Json) -> Bool {
  case
    json.parse(
      json.to_string(found),
      decode.dict(decode.string, decode.dynamic),
    )
  {
    Ok(_) -> True
    Error(_) -> False
  }
}

fn invoke(
  client: Client,
  name: String,
  arguments: json.Json,
  mirrored: List(#(String, String)),
  request_state: Option(String),
  responses: Option(Dict(String, json.Json)),
  decode_output: fn(Option(Value), List(ContentBlock)) -> Result(output, String),
) -> Result(ToolResult(output), Error) {
  let params =
    list.flatten([
      [#("name", json.string(name)), #("arguments", arguments)],
      case request_state {
        Some(state) -> [#("requestState", json.string(state))]
        None -> []
      },
      case responses {
        Some(responses) -> [
          #("inputResponses", json.object(dict.to_list(responses))),
        ]
        None -> []
      },
    ])
  use response <- result.try(request_mirroring(
    client,
    "tools/call",
    Some(name),
    params,
    mirrored,
  ))
  use result_type <- result.try(
    decode_result(response, {
      use found <- wire.optional_string_field("resultType")
      decode.success(found)
    }),
  )
  case result_type {
    Some("input_required") -> {
      use #(requests, state) <- result.try(
        decode_result(response, {
          use requests <- decode.optional_field(
            "inputRequests",
            None,
            decode.optional(decode.dict(
              decode.string,
              raw_input_request_decoder(),
            )),
          )
          use state <- wire.optional_string_field("requestState")
          decode.success(#(requests, state))
        }),
      )
      // The revision requires at least one of the two members.
      use requests <- result.try(case requests, state {
        None, None ->
          Error(Failed(
            MalformedResponse(
              "an input_required result has no inputRequests or requestState",
            ),
            response.call,
          ))
        Some(requests), _ -> Ok(requests)
        None, Some(_) -> Ok(dict.new())
      })
      use requests <- result.try(admit_input_requests(
        client,
        requests,
        response.call,
      ))
      Ok(InputRequired(
        Continuation(
          client,
          name,
          arguments,
          mirrored,
          state,
          dict.keys(requests),
          decode_output,
        ),
        requests,
      ))
    }
    None | Some("complete") -> {
      use #(blocks, is_error) <- result.try(
        decode_result(response, {
          use blocks <- decode.field(
            "content",
            decode.list(wire.content_block_decoder()),
          )
          use is_error <- decode.optional_field("isError", False, decode.bool)
          decode.success(#(blocks, is_error))
        }),
      )
      use structured <- result.try(
        exact(response, ["result", "structuredContent"]),
      )
      case is_error {
        True -> Ok(ToolFailed(blocks, structured))
        False ->
          case decode_output(structured, blocks) {
            Ok(output) -> Ok(Succeeded(output, blocks))
            Error(detail) ->
              Error(Failed(MalformedResponse(detail), response.call))
          }
      }
    }
    Some(other) ->
      Error(Failed(
        MalformedResponse("unknown resultType " <> other),
        response.call,
      ))
  }
}

fn raw_input_request_decoder() -> Decoder(#(String, Value)) {
  use method <- decode.field("method", decode.string)
  use params <- decode.field("params", value.decoder())
  decode.success(#(method, params))
}

fn admit_input_requests(
  client: Client,
  requests: Dict(String, #(String, Value)),
  call: Correlation,
) -> Result(Dict(String, tool.InputRequest), Error) {
  dict.to_list(requests)
  |> list.try_map(fn(entry) {
    let #(key, #(method_name, params)) = entry
    let method = case method_name {
      "elicitation/create" -> Ok(tool.Elicitation)
      "sampling/createMessage" -> Ok(tool.Sampling)
      "roots/list" -> Ok(tool.Roots)
      _ -> Error(Failed(UnsupportedInputRequest(method_name), call))
    }
    use method <- result.try(method)
    case list.contains(client.config.input_methods, method), params {
      False, _ -> Error(Failed(UnsupportedInputRequest(method_name), call))
      True, value.Object(_) -> Ok(#(key, tool.InputRequest(method, params)))
      True, _ ->
        Error(Failed(
          MalformedResponse("input request params must be an object"),
          call,
        ))
    }
  })
  |> result.map(dict.from_list)
}

// --- listings ----------------------------------------------------------------

fn pages(
  client: Client,
  method: String,
  collection: String,
  item: Decoder(a),
) -> Result(List(a), Error) {
  // One listing is one call: every page carries the same correlation.
  let #(client, call) = call_correlation(client)
  page(client, call, method, collection, item, None, [], [], 0, 0)
}

fn page(
  client: Client,
  call: Correlation,
  method: String,
  collection: String,
  item: Decoder(a),
  cursor: Option(String),
  seen: List(String),
  pages: List(List(a)),
  page_count: Int,
  item_count: Int,
) -> Result(List(a), Error) {
  case page_count >= client.config.max_listing_pages {
    True ->
      Error(Failed(ListingLimitExceeded(client.config.max_listing_pages), call))
    False -> {
      let params = case cursor {
        Some(cursor) -> [#("cursor", json.string(cursor))]
        None -> []
      }
      use response <- result.try(request(client, method, None, params))
      use #(items, next) <- result.try(
        decode_result(response, {
          use items <- decode.field(collection, decode.list(item))
          use next <- wire.optional_string_field("nextCursor")
          decode.success(#(items, next))
        }),
      )
      let item_count = item_count + list.length(items)
      let pages = [items, ..pages]
      case item_count > client.config.max_listing_items, next {
        True, _ ->
          Error(Failed(
            ListingLimitExceeded(client.config.max_listing_items),
            call,
          ))
        False, None -> Ok(list.flatten(list.reverse(pages)))
        False, Some(next) ->
          case list.contains(seen, next) {
            True ->
              Error(Failed(
                MalformedResponse("the listing repeated a cursor"),
                call,
              ))
            False ->
              page(
                client,
                call,
                method,
                collection,
                item,
                Some(next),
                [next, ..seen],
                pages,
                page_count + 1,
                item_count,
              )
          }
      }
    }
  }
}

fn tool_declaration_decoder() -> Decoder(tool.Declaration) {
  let hint = fn(key, next) {
    decode.optional_field(key, None, decode.optional(decode.bool), next)
  }
  let annotations = {
    use title <- wire.optional_string_field("title")
    use read_only <- hint("readOnlyHint")
    use destructive <- hint("destructiveHint")
    use idempotent <- hint("idempotentHint")
    use open_world <- hint("openWorldHint")
    decode.success(tool.ToolAnnotations(
      title,
      read_only,
      destructive,
      idempotent,
      open_world,
    ))
  }
  use name <- decode.field("name", decode.string)
  use title <- wire.optional_string_field("title")
  use description <- wire.optional_string_field("description")
  use input_schema <- decode.field("inputSchema", value.decoder())
  use output_schema <- decode.optional_field(
    "outputSchema",
    None,
    decode.optional(value.decoder()),
  )
  use annotations <- decode.optional_field(
    "annotations",
    tool.ToolAnnotations(None, None, None, None, None),
    annotations,
  )
  use icons <- wire.optional_icons
  use meta <- wire.optional_meta
  decode.success(tool.Declaration(
    name:,
    title:,
    description:,
    input_schema:,
    output_schema:,
    annotations:,
    icons:,
    meta:,
  ))
}

// The input schema of a tool that another server declared. The error says why
// an HTTP client must not use the tool.
fn read_schema(
  declaration: tool.Declaration,
) -> Result(parameter_header.InputSchema, String) {
  parameter_header.read(declaration.input_schema)
  |> result.map_error(fn(detail) {
    "the tool's input schema has an x-mcp-header annotation " <> detail
  })
}

/// Every tool the server lists, across all pages.
///
/// Over HTTP, a tool with an invalid `x-mcp-header` annotation in its input
/// schema is left out, as MCP requires, and `call_discovered` refuses it with
/// `InvalidArguments`. The result does not say that a tool is missing. Each
/// listing emits `relay/telemetry.client_tool_hidden_event` once for each tool
/// it leaves out, with the tool's name and the reason. `list_raw` still shows
/// the tool. Relay's own servers cannot publish such a tool: `relay/tool`
/// refuses the definition. An annotation is invalid when:
///
/// - its value is not a string, is empty, or is not an HTTP header name;
/// - two properties use the same name, ignoring case;
/// - its property states a type other than string, integer or boolean. A
///   `number` is invalid. `null` is allowed beside a valid type, as in
///   `["string", "null"]`, but not alone;
/// - it is not on a property reached from the root through `properties`
///   alone, for example inside `items`, `anyOf` or `$defs`.
///
/// Stdio and in-process clients ignore these annotations.
pub fn list_tools(client: Client) -> Result(List(tool.Declaration), Error) {
  use tools <- result.map(pages(
    client,
    "tools/list",
    "tools",
    tool_declaration_decoder(),
  ))
  case client.config.target {
    HttpTarget(..) ->
      list.filter(tools, fn(found) {
        case read_schema(found) {
          Ok(_) -> True
          Error(detail) -> {
            emit.client_tool_hidden(telemetry.ClientToolHiddenMeta(
              tool: found.name,
              detail:,
              client: client.config.label,
            ))
            False
          }
        }
      })
    StdioTarget(_) | InProcessTarget(_) -> tools
  }
}

/// Every static resource the server lists.
pub fn list_resources(
  client: Client,
) -> Result(List(resources.Declaration), Error) {
  pages(client, "resources/list", "resources", {
    use uri <- decode.field("uri", decode.string)
    use name <- decode.field("name", decode.string)
    use title <- wire.optional_string_field("title")
    use description <- wire.optional_string_field("description")
    use mime_type <- wire.optional_string_field("mimeType")
    use size <- decode.optional_field("size", None, decode.optional(decode.int))
    use annotations <- decode.optional_field(
      "annotations",
      None,
      decode.optional(wire.annotations_decoder()),
    )
    use icons <- wire.optional_icons
    use meta <- wire.optional_meta
    decode.success(resources.Declaration(
      uri:,
      name:,
      title:,
      description:,
      mime_type:,
      size:,
      annotations:,
      icons:,
      meta:,
    ))
  })
}

/// Every resource template the server lists.
pub fn list_resource_templates(
  client: Client,
) -> Result(List(resources.TemplateDeclaration), Error) {
  pages(client, "resources/templates/list", "resourceTemplates", {
    use uri_template <- decode.field("uriTemplate", decode.string)
    use name <- decode.field("name", decode.string)
    use title <- wire.optional_string_field("title")
    use description <- wire.optional_string_field("description")
    use mime_type <- wire.optional_string_field("mimeType")
    use annotations <- decode.optional_field(
      "annotations",
      None,
      decode.optional(wire.annotations_decoder()),
    )
    use icons <- wire.optional_icons
    use meta <- wire.optional_meta
    decode.success(resources.TemplateDeclaration(
      uri_template:,
      name:,
      title:,
      description:,
      mime_type:,
      annotations:,
      icons:,
      meta:,
    ))
  })
}

fn prompt_argument_decoder() -> Decoder(prompts.PromptArgument) {
  use name <- decode.field("name", decode.string)
  use title <- wire.optional_string_field("title")
  use description <- wire.optional_string_field("description")
  use required <- decode.optional_field("required", False, decode.bool)
  decode.success(prompts.PromptArgument(name:, title:, description:, required:))
}

/// Every prompt the server lists.
pub fn list_prompts(
  client: Client,
) -> Result(List(prompts.Declaration), Error) {
  pages(client, "prompts/list", "prompts", {
    use name <- decode.field("name", decode.string)
    use title <- wire.optional_string_field("title")
    use description <- wire.optional_string_field("description")
    use arguments <- decode.optional_field(
      "arguments",
      [],
      decode.list(prompt_argument_decoder()),
    )
    use icons <- wire.optional_icons
    use meta <- wire.optional_meta
    decode.success(prompts.Declaration(
      name:,
      title:,
      description:,
      arguments:,
      icons:,
      meta:,
    ))
  })
}

/// Every item of a paginated listing method, such as `"tools/list"` with
/// collection `"tools"`, as exact JSON values. Nothing is left out: unlike
/// `list_tools`, it shows tools with invalid `x-mcp-header` annotations.
pub fn list_raw(
  client: Client,
  method: String,
  collection: String,
) -> Result(List(Value), Error) {
  let #(client, call) = call_correlation(client)
  raw_page(client, call, method, collection, None, [], [], 0, 0)
}

fn raw_page(
  client: Client,
  call: Correlation,
  method: String,
  collection: String,
  cursor: Option(String),
  seen: List(String),
  pages: List(List(Value)),
  page_count: Int,
  item_count: Int,
) -> Result(List(Value), Error) {
  case page_count >= client.config.max_listing_pages {
    True ->
      Error(Failed(ListingLimitExceeded(client.config.max_listing_pages), call))
    False -> {
      let params = case cursor {
        Some(cursor) -> [#("cursor", json.string(cursor))]
        None -> []
      }
      use response <- result.try(request(client, method, None, params))
      use items <- result.try(exact(response, ["result", collection]))
      use items <- result.try(case items {
        Some(value.Array(items)) -> Ok(items)
        _ ->
          Error(Failed(
            MalformedResponse("the listing has no " <> collection),
            call,
          ))
      })
      use next <- result.try(
        decode_result(response, {
          use next <- wire.optional_string_field("nextCursor")
          decode.success(next)
        }),
      )
      let item_count = item_count + list.length(items)
      let pages = [items, ..pages]
      case item_count > client.config.max_listing_items, next {
        True, _ ->
          Error(Failed(
            ListingLimitExceeded(client.config.max_listing_items),
            call,
          ))
        False, None -> Ok(list.flatten(list.reverse(pages)))
        False, Some(next) ->
          case list.contains(seen, next) {
            True ->
              Error(Failed(
                MalformedResponse("the listing repeated a cursor"),
                call,
              ))
            False ->
              raw_page(
                client,
                call,
                method,
                collection,
                Some(next),
                [next, ..seen],
                pages,
                page_count + 1,
                item_count,
              )
          }
      }
    }
  }
}

/// Sends any request method with these params and returns its result object
/// as an exact JSON value. `tools/call`, `prompts/get` and `resources/read`
/// need the `name` their routing header carries; other methods take `None`.
/// No tool schema is known here, so a `tools/call` sends no `Mcp-Param-*`
/// headers; add them with `with_headers`.
pub fn call_raw(
  client: Client,
  method: String,
  name: Option(String),
  params: List(#(String, json.Json)),
) -> Result(Value, Error) {
  let needs_name = case method {
    "tools/call" | "prompts/get" | "resources/read" -> True
    _ -> False
  }
  let #(client, call) = call_correlation(client)
  case needs_name, name {
    True, None ->
      Error(Failed(InvalidArguments(method <> " needs a routing name"), call))
    False, Some(_) ->
      Error(Failed(InvalidArguments(method <> " takes no routing name"), call))
    _, _ -> {
      use response <- result.try(request(client, method, name, params))
      use found <- result.try(exact(response, ["result"]))
      option.to_result(
        found,
        Failed(MalformedResponse("the response has no result"), call),
      )
    }
  }
}

// --- resources, prompts, completion ------------------------------------------

/// Reads a resource.
pub fn read_resource(
  client: Client,
  uri: String,
) -> Result(List(ResourceContents), Error) {
  use response <- result.try(
    request(client, "resources/read", Some(uri), [#("uri", json.string(uri))]),
  )
  decode_result(
    response,
    decode.at(["contents"], decode.list(wire.resource_contents_decoder())),
  )
}

/// Renders a prompt with string arguments.
pub fn get_prompt(
  client: Client,
  name: String,
  arguments: Dict(String, String),
) -> Result(prompts.PromptResult, Error) {
  use response <- result.try(
    request(client, "prompts/get", Some(name), [
      #("name", json.string(name)),
      #(
        "arguments",
        json.object(
          dict.to_list(arguments)
          |> list.map(fn(pair) { #(pair.0, json.string(pair.1)) }),
        ),
      ),
    ]),
  )
  decode_result(response, {
    use description <- wire.optional_string_field("description")
    use messages <- decode.field(
      "messages",
      decode.list({
        use role <- decode.field("role", {
          use found <- decode.then(decode.string)
          case found {
            "user" -> decode.success(content.UserRole)
            "assistant" -> decode.success(content.AssistantRole)
            _ -> decode.failure(content.UserRole, "role")
          }
        })
        use block <- decode.field("content", wire.content_block_decoder())
        decode.success(prompts.PromptMessage(role, block))
      }),
    )
    use meta <- wire.optional_meta
    decode.success(prompts.PromptResult(description, messages, meta))
  })
}

/// Asks the server to complete an argument.
pub fn complete(
  client: Client,
  query: completion.Request,
) -> Result(completion.Values, Error) {
  let reference = case query.reference {
    completion.PromptReference(name) ->
      json.object([
        #("type", json.string("ref/prompt")),
        #("name", json.string(name)),
      ])
    completion.ResourceReference(uri_template) ->
      json.object([
        #("type", json.string("ref/resource")),
        #("uri", json.string(uri_template)),
      ])
  }
  let context = case dict.to_list(query.context) {
    [] -> []
    known -> [
      #(
        "context",
        json.object([
          #(
            "arguments",
            json.object(
              list.map(known, fn(pair) { #(pair.0, json.string(pair.1)) }),
            ),
          ),
        ]),
      ),
    ]
  }
  use response <- result.try(
    request(client, "completion/complete", None, [
      #("ref", reference),
      #(
        "argument",
        json.object([
          #("name", json.string(query.argument)),
          #("value", json.string(query.value)),
        ]),
      ),
      ..context
    ]),
  )
  decode_result(
    response,
    decode.at(["completion"], {
      use values <- decode.field("values", decode.list(decode.string))
      use total <- decode.optional_field(
        "total",
        None,
        decode.optional(decode.int),
      )
      use has_more <- decode.optional_field(
        "hasMore",
        None,
        decode.optional(decode.bool),
      )
      decode.success(completion.Values(values, total, has_more))
    }),
  )
}

// --- listening ---------------------------------------------------------------

/// An open `subscriptions/listen` stream. Read it from the process that
/// opened it.
pub opaque type Subscription {
  Subscription(
    stream: Stream,
    id: String,
    notifications: List(Notification),
    call: Correlation,
  )
}

/// Opens a stream for these notifications; `ResourceUpdated(uri)` subscribes
/// to one resource. Returns once the server acknowledged it. One request budget
/// covers dynamic headers, transport opening and acknowledgement. The relative
/// timeout stops applying after acknowledgement; over HTTP the established
/// stream lasts until the listen timeout (`with_listen_timeout`), and explicit
/// absolute deadlines and cancellation continue to apply to it.
pub fn listen(
  client: Client,
  notifications: List(Notification),
) -> Result(Subscription, Error) {
  let #(client, call) = call_correlation(client)
  use Nil <- result.try(check_idempotency_key(client, call))
  let id = new_id()
  let body =
    envelope(client, id, "subscriptions/listen", [
      #("notifications", v2026.filter_to_json(subs.filter_of(notifications))),
    ])
  let budget = budget(client, call)
  use #(first, stream) <- result.try(client.peer.listen(
    Outgoing(body, id, "subscriptions/listen", None, []),
    budget,
  ))
  let opened = {
    use confirmed <- result.try(acknowledgement(first, id, call))
    use Nil <- result.map(stream.establish())
    Subscription(stream, id, confirmed, call)
  }
  use error <- result.map_error(opened)
  stream.close()
  error
}

/// The notifications the server confirmed for this stream.
pub fn listening(subscription: Subscription) -> List(Notification) {
  subscription.notifications
}

/// Waits at most `wait` for the next notification; `Ok(None)` means none
/// arrived within `wait`. Keepalives and other stream traffic that carry no
/// notification do not end the wait early. The stream stays open after a
/// wait. Over stdio and in process a stream keeps up to 256 unread
/// notifications; one more ends it with `MalformedResponse`. A terminal transport or
/// protocol failure closes the stream and releases its request owner.
pub fn next_notification(
  subscription: Subscription,
  wait: Duration,
) -> Result(Option(Notification), Error) {
  case subscription.stream.next(int.max(0, ms(wait))) {
    Error(error) -> Error(error)
    Ok(None) -> Ok(None)
    Ok(Some(frame)) ->
      case notification(frame, subscription.id, subscription.call) {
        Ok(notification) -> Ok(Some(notification))
        Error(error) -> {
          subscription.stream.close()
          Error(error)
        }
      }
  }
}

/// Ends the stream; other requests on the client continue.
pub fn close_subscription(subscription: Subscription) -> Nil {
  subscription.stream.close()
}

fn parse_frame(frame: BitArray, call: Correlation) -> Result(Dynamic, Error) {
  bit_array.to_string(frame)
  |> result.try(fn(text) {
    json.parse(text, decode.dynamic) |> result.replace_error(Nil)
  })
  |> result.replace_error(Failed(
    MalformedResponse("a stream event is not valid JSON"),
    call,
  ))
}

fn subscription_matches(message: Dynamic, id: String) -> Bool {
  decode.run(
    message,
    decode.at(
      ["params", "_meta", "io.modelcontextprotocol/subscriptionId"],
      decode.string,
    ),
  )
  == Ok(id)
}

fn acknowledgement(
  frame: BitArray,
  id: String,
  call: Correlation,
) -> Result(List(Notification), Error) {
  use message <- result.try(parse_frame(frame, call))
  case
    decode.run(message, decode.at(["method"], decode.string)),
    subscription_matches(message, id)
  {
    Ok("notifications/subscriptions/acknowledged"), True ->
      decode.run(
        message,
        decode.at(["params", "notifications"], {
          let flag = fn(key, next) {
            decode.optional_field(key, False, decode.bool, next)
          }
          use tools <- flag("toolsListChanged")
          use resources <- flag("resourcesListChanged")
          use prompts <- flag("promptsListChanged")
          use uris <- decode.optional_field(
            "resourceSubscriptions",
            [],
            decode.list(decode.string),
          )
          decode.success(subs.Filter(tools, resources, prompts, uris))
        }),
      )
      |> result.map(subs.notifications_of)
      |> result.replace_error(Failed(
        MalformedResponse("the acknowledgement has no notification filter"),
        call,
      ))
    _, _ ->
      case decode.run(message, decode.at(["error"], rpc_error_decoder(call))) {
        Ok(error) -> Error(error)
        Error(_) ->
          Error(Failed(
            MalformedResponse(
              "the stream did not begin with its acknowledgement",
            ),
            call,
          ))
      }
  }
}

fn notification(
  frame: BitArray,
  id: String,
  call: Correlation,
) -> Result(Notification, Error) {
  use message <- result.try(parse_frame(frame, call))
  case subscription_matches(message, id) {
    False ->
      Error(Failed(MalformedResponse("a stream event is not correlated"), call))
    True ->
      case decode.run(message, decode.at(["method"], decode.string)) {
        Ok("notifications/tools/list_changed") ->
          Ok(subscriptions.ToolsListChanged)
        Ok("notifications/resources/list_changed") ->
          Ok(subscriptions.ResourcesListChanged)
        Ok("notifications/prompts/list_changed") ->
          Ok(subscriptions.PromptsListChanged)
        Ok("notifications/resources/updated") ->
          decode.run(message, decode.at(["params", "uri"], decode.string))
          |> result.map(subscriptions.ResourceUpdated)
          |> result.replace_error(Failed(
            MalformedResponse("a resource update has no uri"),
            call,
          ))
        _ ->
          Error(Failed(
            MalformedResponse("a stream event has an unknown method"),
            call,
          ))
      }
  }
}
