# Migrating Relay

| From | To         | Read                                                              |
| ---- | ---------- | ----------------------------------------------------------------- |
| 0.6  | unreleased | [Changes after 0.6.0](#changes-after-060)                         |
| 0.5  | 0.6        | [Migrating from Relay 0.5 to 0.6](#migrating-from-relay-05-to-06) |
| 0.2  | 0.3        | [Migrating from Relay 0.2 to 0.3](#migrating-from-relay-02-to-03) |

The [changelog](https://github.com/gleam-dream/relay/blob/main/CHANGELOG.md) lists the changes of every other version.

# Changes after 0.6.0

## Relay needs HTTP Gun 0.6

**What changed.** Relay needs `http_gun >= 0.6.0 and < 0.7.0`. In HTTP Gun 0.6, `http_gun.with_body_limit` takes no overflow argument, bounds every response however it is read, and the smallest of several limits applies.

**Why.** A limit that is set and then ignored gives no sign that it is ignored.

**What to do.** If your application uses HTTP Gun itself, move it to 0.6 and follow the [HTTP Gun changelog](https://github.com/gleam-dream/http_gun/blob/main/CHANGELOG.md). If you give Relay a client with a body limit, set the limit on Relay instead:

```gleam
// Before
config |> client.with_http_client(http_gun.with_body_limit(gun, 100_000, http_gun.Fail))

// After
endpoint
|> client.with_http_client(client.Lent(gun))
|> client.http
|> client.with_max_response_bytes(100_000)
```

A body limit that stays on the HTTP Gun client ends a `listen` stream with `ResponseTooLarge` once the whole stream passes the limit. The keepalive comments that a server sends on a quiet stream count too.

## An HTTP server is described by an endpoint

**What changed.** `client.http` takes a `client.Endpoint` instead of a URL, and returns a `Config` instead of a `Result`. `client.endpoint(url)` reads the URL and returns the `Result`. The settings that only HTTP has now take and return an `Endpoint`: `with_headers`, `allow_plaintext_headers`, `with_listen_timeout` and `with_http_client`.

`with_http_client` takes a `client.HttpClient`: `Lent(gun)` for your own HTTP Gun client, or `Own(connect_timeout:, ca_cert_file:)` for the one that Relay starts. `Own` replaces `with_ca_cert_file`, and `with_connect_timeout` for HTTP. `with_connect_timeout` now belongs to a stdio child: it takes and returns a `Command`.

**Why.** Relay ignored these settings without an error where they had no effect. A stdio client took request headers and never sent them. A client on your own HTTP Gun client took a CA certificate file and a connect timeout, and used neither. None of this compiles now.

**What to do.** Replace `client.http(url)` with `client.endpoint(url)`, set what only HTTP has, then call `client.http`. The other setters stay after it:

```gleam
// Before
use config <- result.try(client.http(url))
config
|> client.with_headers(headers)
|> client.with_timeout(duration.seconds(5))
|> client.with_ca_cert_file("ca.pem")
|> client.connect

// After
use endpoint <- result.try(client.endpoint(url))
endpoint
|> client.with_headers(headers)
|> client.with_http_client(client.Own(
  connect_timeout: duration.seconds(10),
  ca_cert_file: Some("ca.pem"),
))
|> client.http
|> client.with_timeout(duration.seconds(5))
|> client.connect
```

Replace `client.with_http_client(config, gun)` with `client.with_http_client(endpoint, client.Lent(gun))`. If you also set a CA certificate file or a connect timeout there, it had no effect. Set it on your HTTP Gun client, or remove it. Remove the HTTP settings from a stdio or in-process client.

## A client view keeps the limits it already has

**What changed.** Of several deadlines set with `client.with_deadline` the earliest applies. `client.with_cancellation` adds a token, and any token of the view ends its operations. Before, the last deadline and the last token replaced the others. With `client.Lent`, a deadline and a token on your HTTP Gun client also stay in force when a Relay view has its own.

**Why.** A library that set its own deadline or token on a client it was given removed the application's, and nothing reported it.

**What to do.** The compiler does not find these places. Look for code that calls either function on a view that already has a deadline or a token, to give it a later deadline or another token. Start from the client without the limit instead:

```gleam
// Before: the second deadline replaced the first
let brief = client.with_deadline(peer, soon)
let long = client.with_deadline(brief, late)

// After
let brief = client.with_deadline(peer, soon)
let long = client.with_deadline(peer, late)
```

## A deadline on a lent client is `DeadlinePassed`

**What changed.** When a deadline that you set with `http_gun.with_deadline` on a `Lent` client ends a call or a stream, the reason is `DeadlinePassed`. It was `TimedOut`. `is_retryable` is `False` for it, and `client.kind` stays `Timeout`.

**Why.** Once the deadline has passed, every later call through the same client fails. `TimedOut` means a limit that a new call gets again.

**What to do.** A loop that asks `is_retryable` needs no change, and now stops. If you match `TimedOut` to recognise your own deadline, match `DeadlinePassed`.

## A server error leaves the call in doubt

**What changed.** `client.evidence` is `MaybeSent` for an `HttpStatus` of 500 or more that carries no JSON-RPC error, and `client.is_retryable(error, idempotent: True)` is `True` for it. The evidence was `Completed`, and `is_retryable` was `False`. The statuses 501, 503 and 505 do not change, and neither do those below 500. An endpoint mounted with `http.handle` or `http.mist_handler` that stops or dies during a call answers 500; it answered 499 or 503, which a client reads as a refused request although the tool may have started.

**Why.** A gateway answers 504 when it stops waiting for the server, which may still run the tool. `Completed` said that the exchange had ended, so a program could record a call as failed that had taken effect.

**What to do.** The compiler does not show this change. A program that reconciles `MaybeSent` calls now also gets these. A loop on `is_retryable` with `idempotent: True` now tries them again, so it needs a limit of attempts, as for a timeout.

## A stdio child is described by a command

**What changed.** `client.stdio` takes one `client.Command` instead of an executable and its arguments. Build the command with `client.command(executable, arguments)`. `client.with_environment`, `client.with_max_pending_calls` and `client.with_connect_timeout` now take and return a `Command`, not a `Config`. So does the new `client.with_exit_grace`.

**Why.** Only a stdio child has these settings, but every `Config` took them. `with_max_pending_calls` did nothing on an HTTP or in-process client, and `connect` refused an environment there. Both mistakes no longer compile. Every caller of `stdio` gets a compile error on purpose, because [the life of the child changed too](#a-stdio-child-ends-with-its-client).

**What to do.** Replace `client.stdio(executable, arguments)` with `client.command(executable, arguments) |> client.stdio`. Move `with_environment`, `with_max_pending_calls` and `with_connect_timeout` before `client.stdio`. All other setters stay after it:

```gleam
// Before
client.stdio("my-server", ["--flag"])
|> client.with_timeout(duration.seconds(5))
|> client.with_environment([#("TOKEN", token)])
|> client.with_max_pending_calls(16)
|> client.connect

// After
client.command("my-server", ["--flag"])
|> client.with_environment([#("TOKEN", token)])
|> client.with_max_pending_calls(16)
|> client.stdio
|> client.with_timeout(duration.seconds(5))
|> client.connect
```

Remove these setters from an in-process client. For the connect timeout of an HTTP client, see [above](#an-http-server-is-described-by-an-endpoint).

An exhaustive `case` over `client.ConfigField` needs a branch for the new `ExitGrace`. `connect` returns `InvalidConfig(ExitGrace)` for a negative exit grace.

## A stdio child ends with its client

**What changed.** On Linux and macOS, the stdio child and everything it started now end after `client.close`, and also when the application ends or is killed. After its input has ended, the child has 10 seconds to finish. Then it gets `TERM`, and 2 seconds later `KILL`.

**Why.** A program that ignored the end of its input kept running after its client was gone.

**What to do.** Give a server that needs longer to finish more time:

```gleam
client.command("my-server", [])
|> client.with_exit_grace(duration.seconds(60))
|> client.stdio
```

A program that must live on after the child has to leave the process group of the child, as a daemon does. An executable text file without a `#!` line now runs as a shell script. Before, it could not be started.

# Migrating from Relay 0.5 to 0.6

## A client that has ended has its own reasons

**What changed.** `client.Reason` has two new reasons. Both say that no later call through the same client value can succeed:

- `DeadlinePassed(evidence)`: the view's own deadline, set with `client.with_deadline`, has passed. When that deadline and the client's timeout fall on the same moment, this is the reason.
- `ClientClosed(evidence)`: the client was closed, or its stdio child, its in-process runtime or its own connection pool is gone, or the process that connected it crashed or was killed. Over HTTP the client also closes when that process returns; a stdio or in-process client then goes on.

`TimedOut` now means only a time limit of the configuration: the request, connect or listen timeout. `ConnectionClosed` means that the server or the network ended one request or stream.

**Why.** `client.is_retryable` said `True` for these failures. A program that trusted it repeated a call that could never succeed, tens of thousands of times a second.

**What needs no change.** A loop on `is_retryable` now stops, without a change:

```gleam
case client.is_retryable(error, idempotent: True) {
  True -> listen_again()
  False -> Error(error)
}
```

After a listen timeout `is_retryable(error, idempotent: True)` stays `True`, so this loop still reopens the stream.

**What to do.** Look for matches on `client.reason`. They still compile, but the failures below have another reason now. They fall to the `_` arm, or reach an arm that you already have for the new reason, as in the last row:

| Failure                                                                           | Before             | Now                | Kind                                 |
| --------------------------------------------------------------------------------- | ------------------ | ------------------ | ------------------------------------ |
| The view's deadline passed                                                        | `TimedOut`         | `DeadlinePassed`   | `Timeout`, as before                 |
| A call or listen through a closed client                                          | `ConnectionClosed` | `ClientClosed`     | `Unreachable`, as before             |
| A call or listen after the stdio child exited, or while it exits                  | `ConnectionClosed` | `ClientClosed`     | `Unreachable`, as before             |
| A call or listen after Relay closed a stdio child for invalid output              | `ConnectionClosed` | `ClientClosed`     | `Unreachable`, as before             |
| A stdio or in-process stream whose client closed or child exited                  | `ConnectionClosed` | `ClientClosed`     | `Unreachable`, as before             |
| A call, an opening `listen` or an HTTP stream that `client.close` ended           | `Cancelled`        | `ClientClosed`     | `Cancellation` becomes `Unreachable` |
| A call or stream that was open when your own HTTP Gun client stopped or restarted | `Cancelled`        | `ConnectionClosed` | `Cancellation` becomes `Unreachable` |

The call during which a stdio child wrote invalid output still fails with `MalformedResponse`.

Your own `client.close` gives `ClientClosed` to everything it ends. A program that connects again after `ClientClosed`, or after the kind `Unreachable`, would therefore also do so while it shuts down. Connect again only when your program did not close the client:

```gleam
// Before
case client.reason(error) {
  client.TimedOut(_) -> report_late()
  client.ConnectionClosed(_) -> connect_again()
  _ -> Error(error)
}

// After
case client.reason(error) {
  client.TimedOut(_) | client.DeadlinePassed(_) -> report_late()
  client.ConnectionClosed(_) -> connect_again()
  client.ClientClosed(_) if !shutting_down -> connect_again()
  _ -> Error(error)
}
```

Replace a retry rule built from `client.kind` and `client.evidence` with `client.is_retryable`. The kind of a passed deadline is still `Timeout` and the kind of a closed client is `Unreachable`, so such a rule still repeats a call that cannot succeed:

```gleam
// Before
case client.kind(error), client.evidence(error) {
  client.Timeout, client.NotSent -> try_again()
  _, _ -> Error(error)
}

// After
case client.is_retryable(error, idempotent: False) {
  True -> try_again()
  False -> Error(error)
}
```

`client.name` returns `deadline_passed.*` and `client_closed.*` for the new reasons. Change log filters and alerts that look for `timed_out.*`, `connection_closed.*` or `cancelled.*`.

**A refused host is no longer retryable.** The reason and its kind stay the same, and only the answer of `is_retryable` changes:

| Failure                                                      | Reason    | `is_retryable` before | `is_retryable` now |
| ------------------------------------------------------------ | --------- | --------------------- | ------------------ |
| The HTTP client's own destination policy refused the server  | `Refused` | `True`                | `False`            |
| The signer of the HTTP client's own certificate did not sign | `Refused` | `True`                | `False`            |

The policy does not change by itself, so the same call is refused again. When the policy refused an address that the host's name resolved to, a later attempt may get another address and succeed. A signer that could not be reached may sign later. Relay cannot tell these cases apart. If your program wants to try again, match `client.Refused` and limit the attempts.

**Two limits with your own HTTP Gun client.** With `client.with_http_client`, `is_retryable` can stay `True` although the HTTP Gun client has ended:

- A deadline that you set on the HTTP Gun client itself is reported as `TimedOut`, because Relay cannot read it. Set the deadline with `client.with_deadline` instead.
- A stopped HTTP Gun client is reported as `ConnectionClosed`, because HTTP Gun says the same while its supervisor restarts it. Bound the attempts of your loop, or stop the loop before you stop the client.

`client.close` does not stop your HTTP Gun client, as before, so later calls through it are still sent and do not fail with `ClientClosed`.

## An invalid header annotation stops the definition

**What changed.** `tool.with_input_schema` panics when the schema holds an `x-mcp-header` annotation that MCP does not allow, for example on a `number`. The message names the tool and the reason. This does not depend on the transport, so a tool that you serve only over stdio or in process stops too, although it worked until now.

**Why.** Nothing told the author of the tool. Over HTTP the client hid the tool or refused the call, and an endpoint could refuse every call to it.

**What to do.** Correct the annotation, or remove it. The documentation of `client.list_tools` lists what is invalid.

```gleam
// Before: accepted, and refused only over HTTP. MCP allows no `number`.
#("ratio", value.Object([
  #("type", value.String("number")),
  #("x-mcp-header", value.String("Ratio")),
]))

// After
#("ratio", value.Object([#("type", value.String("number"))]))
```

A program that takes schemas from another server and publishes them again panics too when one holds such an annotation. Over HTTP, `client.list_tools` already leaves these tools out, and `telemetry.client_tool_hidden_event` reports each one. Over stdio and in process `client.list_tools` still returns them, and so does `client.list_raw` everywhere. Remove the annotation from such a schema before you publish it.

# Migrating from Relay 0.2 to 0.3

Relay 0.3.0 is a breaking release. Change the dependencies in `gleam.toml` first:

```toml
relay = ">= 0.3.0 and < 0.4.0"
json_blueprint = ">= 3.0.0 and < 4.0.0"
```

If your application imports Sinal or HTTP Gun itself, move those to `sinal >= 0.2.0 and < 0.3.0` and `http_gun >= 0.4.0 and < 0.5.0`, and read their own migration guides ([JSON Blueprint](https://github.com/gleam-dream/json_blueprint/blob/main/docs/MIGRATION.md), [Sinal](https://github.com/gleam-dream/sinal/blob/main/docs/MIGRATION.md), [HTTP Gun](https://github.com/gleam-dream/http_gun/blob/main/docs/MIGRATION.md)). Then work through the sections below. They are ordered by how many applications they affect.

| Change                                                                                            | Who must act                                                          |
| ------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------- |
| [Stdio servers need `-noinput`](#stdio-servers-need--noinput)                                     | Every stdio server                                                    |
| [`stdio.Config` is a record](#stdioconfig-is-a-record)                                            | Stdio servers that configure `serve_with`                             |
| [Stdio children get an allow-listed environment](#stdio-children-get-an-allow-listed-environment) | Clients that launch a stdio server needing environment variables      |
| [Invalid tool arguments are a tool error](#invalid-tool-arguments-are-a-tool-error)               | Clients that match `-32602` for argument errors; telemetry consumers  |
| [`next_notification` waits the whole wait](#next_notification-waits-the-whole-wait)               | HTTP subscribers that relied on an early `Ok(None)`                   |
| [HTTP listen streams have a lifetime](#http-listen-streams-have-a-lifetime)                       | HTTP subscribers that keep one stream open for more than an hour      |
| [`http.stop` waits for the listener to close](#httpstop-waits-for-the-listener-to-close)          | Code that polls the port after `http.stop`, or relies on a 5 s cutoff |
| [`reducer.Received` takes a decoded frame](#reducerreceived-takes-a-decoded-frame)                | Custom transports that drive `relay/reducer` directly                 |
| [New `ConfigField` and `StdioError` variants](#new-configfield-and-stdioerror-variants)           | Code with an exhaustive `case` over these types                       |
| [Wire changes](#wire-changes)                                                                     | Peers that depended on the old header encoding or on dropped requests |

New in 0.3.0 and not breaking: `telemetry.arguments_rejected_event`, `reducer.outcome_rejected_arguments`, `client.with_environment`, `client.with_listen_timeout`, `reducer.decode`, `reducer.frame_correlation`, `runtime.send_decoded`, and HTTP client support for event-stream responses to ordinary requests.

## Stdio servers need `-noinput`

**What changed.** `stdio.serve` and `stdio.serve_with` read standard input through one port of their own. A VM started without `-noinput` runs its own terminal reader on standard input, and `serve` now returns `Error(StdinOwnedByVm)` before reading anything. After `serve` starts, every logger handler that wrote to standard output writes to standard error for the rest of the VM's life, and the runtime's `io` output goes to standard error.

**Why.** With two readers on standard input, the VM's reader could take bytes of a request, so a short request went unanswered while standard input stayed open. Log lines on standard output corrupted the protocol stream.

**What to do.** Start the server's VM with `-noinput`, for example in the command the host launches:

```sh
ERL_FLAGS=-noinput gleam run -m my_server
```

Do not print to standard output from processes started before `serve`, and do not use `erlang:display`, which writes to the descriptor directly.

## `stdio.Config` is a record

**What changed.** `stdio.Config` is a public record with three fields, `runtime`, `write_timeout` and `max_unframed_bytes`. `stdio.with_runtime` and `stdio.with_chunk_size` are removed, and so is `StdioError.InvalidChunkSize`. A write to standard output that takes longer than `write_timeout` (default 5 s) ends `serve` with `StdoutBroken`. Standard input that the server has read but not yet framed is bounded by `max_unframed_bytes` (default 4 MiB, four times the default frame limit): past it the server stops reading and `serve` returns `UnframedInputTooLarge`. The limit must be at least the runtime's frame limit and 64 KiB, else `serve` returns `InvalidUnframedLimit` before any I/O. A request that arrives while the runtime's exchange limit is reached now gets JSON-RPC error `-32000` instead of no answer.

**Why.** A parent that stopped reading held the server forever, and a parent that kept writing while a slow write held the server grew the server's memory without limit. The chunk size no longer bounded anything, because the port delivers what each read returns.

**What to do.**

```gleam
// 0.2
stdio.serve_with(service, context, stdio.config() |> stdio.with_runtime(limits))

// 0.3
stdio.serve_with(service, context, stdio.Config(..stdio.config(), runtime: limits))
```

Delete every `with_chunk_size` call. Set `write_timeout` when your parent may read more slowly than 5 s per reply:

```gleam
stdio.Config(..stdio.config(), write_timeout: duration.seconds(30))
```

Raise `max_unframed_bytes` when you raise the runtime's frame limit above 1 MiB, or when the parent sends large bursts:

```gleam
stdio.Config(..stdio.config(), max_unframed_bytes: 16 * 1024 * 1024)
```

## Stdio children get an allow-listed environment

**What changed.** A child launched with `client.stdio` no longer inherits the application's environment. It receives `HOME`, `LOGNAME`, `PATH`, `SHELL`, `TERM` and `USER` (on Windows `APPDATA`, `HOMEDRIVE`, `HOMEPATH`, `LOCALAPPDATA`, `PATH`, `PROCESSOR_ARCHITECTURE`, `SYSTEMDRIVE`, `SYSTEMROOT`, `TEMP`, `USERNAME`, `USERPROFILE` and `PROGRAMFILES`; Windows names match without regard to case, so `Path` is kept), plus the variables you pass with the new `client.with_environment`.

**Why.** Every secret in the application's environment reached every tool process it launched.

**What to do.** Pass each variable the server needs:

```gleam
client.stdio("my-server", [])
|> client.with_environment([#("API_KEY", key)])
```

A name must be non-empty and contain no `=`, and no name or value may contain a NUL byte; `connect` refuses the configuration otherwise with `InvalidConfig(Environment)`. Setting an environment on an HTTP or in-process target is refused the same way. After 0.6.0 that does not compile, and the example above starts with `client.command("my-server", [])` and ends with `client.stdio`: see [A stdio child is described by a command](#a-stdio-child-is-described-by-a-command).

The allow-list holds against the environment as it is when the child launches. It does not hold against another process in the same VM that calls `os:putenv` while the child launches: a variable set in that moment can reach the child. Set the environment of the VM before you connect, and pass secrets with `with_environment`.

## Invalid tool arguments are a tool error

**What changed.** A `tools/call` whose arguments do not decode is answered with a successful JSON-RPC response carrying an `isError` result. Its text starts with `Invalid arguments:` and names the path and JSON Blueprint's own description of the failure, such as `$["text"]: expected a string`, never the value that was sent. A message your input codec wrote (with `codec.try_map` or `codec.decode_failure`) never reaches the caller: the text says `custom validation failed` at that path instead. The server's observers receive the codec's message in the new `[relay, invocation, arguments_rejected]` telemetry event (`telemetry.arguments_rejected_event()`, fields `tool`, `path` and `detail`), and a transport that drives the reducer reads it with `reducer.outcome_rejected_arguments`. A Relay client sees `Ok(client.ToolFailed(blocks, None))` where 0.2 returned `Error` with `RpcError(-32602, ..)`. The invocation telemetry reports status `ToolFailed` instead of `Failed`.

**Why.** MCP `2026-07-28` reports input validation as a tool execution error, so the model can correct its call.

**What to do.** Handle `ToolFailed` (already required for handler failures). Replace any match on `-32602` for argument errors with a match on `ToolFailed`. Requests with a malformed envelope, such as a missing tool name, still get `-32602`. To log why your own codec refused arguments, observe `telemetry.arguments_rejected_event()`; its `detail` can contain the value your message names, so treat it as you treat the arguments.

## `next_notification` waits the whole wait

**What changed.** Over HTTP, `client.next_notification(subscription, wait)` returns `Ok(None)` only when the whole `wait` passed without a notification. In 0.2 a keepalive or another event without a notification ended the wait early with `Ok(None)`. Stdio and in-process subscriptions already behaved this way.

**What to do.** Treat `Ok(None)` as "the wait ended", never as "the stream is idle" or "the stream ended" (a closed stream is an `Error`). Pass a shorter `wait` if you need to return sooner.

## HTTP listen streams have a lifetime

**What changed.** Every HTTP request now runs under a finite deadline. Ordinary calls (everything except `listen`) keep the request timeout, 30 s by default, set with `client.with_timeout`; the listen timeout applies only to `listen`. An established `subscriptions/listen` stream over HTTP stays open for the client's listen timeout, 1 hour by default, or until an earlier `with_deadline` on the view. Then `next_notification` returns an error with `TimedOut`. After 0.5.1 the view's deadline gives [`DeadlinePassed`](#a-client-that-has-ended-has-its-own-reasons) instead.

**What to do.** Reopen the subscription with `client.listen` when it ends with `TimedOut`. Change the lifetime with `client.with_listen_timeout(config, duration.hours(4))`; a zero or negative timeout is refused with `InvalidConfig(ListenTimeout)`. Stdio and in-process subscriptions have no such bound.

## `http.stop` waits for the listener to close

**What changed.** `http.stop` returns once the endpoint has exited. For a listener started with `http.start` or `http.supervised`, its listening socket is closed by then, so a new connection is refused, and a request in flight has been cut off. In 0.2 `stop` returned after at most 5 s, possibly while the socket still accepted connections.

**What to do.** Remove any loop that waits for the port to refuse connections after `stop`. If your shutdown path relied on `stop` returning within 5 s, put your own bound around it.

## `reducer.Received` takes a decoded frame

**What changed.** `reducer.Received(exchange, context, bytes, correlation)` is now `reducer.Received(exchange, context, frame, correlation)` with `frame: reducer.Frame`. `runtime.send_frame` keeps its signature but no longer gives up after 5 s: it waits while the runtime is busy and returns `RuntimeStopped` if the runtime exits.

**Why.** Each inbound frame is parsed once. The waiting `send_frame` is the back-pressure that holds a transport's reader while the runtime writes to a slow peer.

**What to do.**

```gleam
// 0.2
reducer.step(state, reducer.Received(exchange, context, bytes, None))

// 0.3
reducer.step(state, reducer.Received(exchange, context, reducer.decode(bytes), None))
```

A transport that needs the decoded request before submitting it can call `reducer.decode` itself and submit the result with `runtime.send_decoded`.

## New `ConfigField` and `StdioError` variants

An exhaustive `case` needs a branch for each:

- `client.ConfigField`: `ListenTimeout` and `Environment`.
- `stdio.StdioError`: `InvalidWriteTimeout(timeout)`, `InvalidUnframedLimit(bytes)`, `UnframedInputTooLarge(limit)` and `StdinOwnedByVm`. `InvalidChunkSize` is removed.

## Wire changes

These need no code change in a Relay application, but a peer may notice them:

- `Mcp-Name` is sent plain, or in the `=?base64?...?=` form for values that are not plain ASCII, as MCP `2026-07-28` requires. It is never percent-encoded. A Relay endpoint compares the header with the body literally, after decoding the Base64 form only. `relay/testing.request` builds the header the same way.
- Over HTTP, a body deeper than the depth limit is refused with the depth error even when it is not valid JSON. Both answers are HTTP 400.
- Every event stream from a Relay endpoint carries `connection: close` and ends with its final chunk. A subscription the endpoint ends reports `ConnectionClosed(Completed)` to a Relay client.
- The stdio client never writes a queued request whose caller already gave up, and answers it with not-sent evidence. It ignores a response that arrives after its request was cancelled, for the last 256 requests given up in flight; any other unrelated response still fails the call.
