# Changelog

This file starts after Relay 0.5.1. For earlier versions, see the
[migration guide](docs/MIGRATION.md) and the Git history.

## Unreleased

### Breaking

- **Relay needs HTTP Gun 0.6, and a body limit on your own HTTP Gun client now
  applies to every response.** Relay used to replace it for a call, and HTTP Gun
  ignored it for a `listen` stream. Now the smaller of your limit and
  `client.with_max_response_bytes` ends a call. Your limit also ends a `listen`
  stream once the stream has carried that many bytes. If you give Relay a client
  with `http_gun.with_body_limit`, remove that limit and set
  `client.with_max_response_bytes`: for a `listen` stream it limits each event.
  The [migration guide](docs/MIGRATION.md#relay-needs-http-gun-06) shows what to
  change.

- **`client.http` takes a `client.Endpoint`, so every call of it must change.**
  `client.endpoint(url)` reads the URL and returns the `Result`; `client.http`
  turns the endpoint into a `Config`. `with_headers`, `allow_plaintext_headers`,
  `with_listen_timeout` and `with_http_client` are settings of the endpoint and
  come before `http`:

  ```gleam
  // Before
  use config <- result.try(client.http(url))
  config |> client.with_headers(headers) |> client.connect

  // After
  use endpoint <- result.try(client.endpoint(url))
  endpoint |> client.with_headers(headers) |> client.http |> client.connect
  ```

  Before, a stdio client took request headers and never sent them. The
  [migration guide](docs/MIGRATION.md#an-http-server-is-described-by-an-endpoint)
  shows what to change.

- **`client.with_http_client` takes `Lent(gun)` or
  `Own(connect_timeout:, ca_cert_file:)`, and `client.with_ca_cert_file` is
  removed.** With your own HTTP Gun client, Relay ignored a CA certificate file
  and a connect timeout. Now you give either your client or the settings of
  Relay's.
- **`client.with_connect_timeout` is a setting of a stdio child** and takes a
  `client.Command`. For HTTP it is a field of `Own`.
- **`client.with_deadline` keeps the earliest deadline, and
  `client.with_cancellation` adds a token.** Before, the last call replaced what
  the view had, so a library could remove the application's limit. The compiler
  does not find code that relied on it: see the
  [migration guide](docs/MIGRATION.md#a-client-view-keeps-the-limits-it-already-has).

- **A passed deadline on your own HTTP Gun client is `DeadlinePassed`, which is
  never retryable.** It was `TimedOut`, and `is_retryable` could advise another
  call, although every later call through that client fails too. A match on
  `TimedOut` for this case still compiles and no longer finds it. The
  [migration guide](docs/MIGRATION.md#a-deadline-on-a-lent-client-is-deadlinepassed)
  shows what to change.

- **An HTTP server error without a JSON-RPC error, such as a gateway's 502 or
  504, is `MaybeSent`, and an idempotent call is retryable after it.** It was
  `Completed` and never retryable, although the server may have run the tool.
  501, 503 and 505 stay `Completed`. A mounted endpoint that stops or dies during
  a call answers 500 in place of 499 or 503, because the tool has started. The
  compiler does not show this change. See the [migration guide](docs/MIGRATION.md#a-server-error-leaves-the-call-in-doubt)
  and [ADR 0025](docs/adr/0025-leave-a-call-in-doubt-after-a-server-error.md).

### Added

- `client.with_exit_grace(command, duration)` sets how long a stdio child may take
  to finish once its input has ended. The default is 10 seconds. `connect` refuses
  a negative time with `InvalidConfig(ExitGrace)`, a new `client.ConfigField`. An
  exhaustive `case` over that type needs a branch for it.

### Fixed

- **An HTTP call may wait in silence for as long as `client.with_timeout`
  allows.** The idle timeout of the HTTP client ended it after 30 seconds without
  a byte, so a tool that worked for longer failed with `TimedOut(MaybeSent)`
  under any longer timeout. The idle timeout of a client that you lend to Relay
  no longer ends calls either. It still ends a quiet `listen` stream, which
  `client.with_listen_timeout` now documents.

### Changed

- `ResponseTooLarge` names the limit that ended the response. With a smaller
  limit on your own HTTP Gun client it named Relay's.
- A `listen` event over `client.with_max_response_bytes` always ends the stream
  with `ResponseTooLarge`. It was accepted when it arrived in one piece.
- A streamed answer fails with `ResponseTooLarge` as soon as the bytes received
  pass the limit. An answer used to be accepted when the same piece of the stream
  that passed the limit also completed it.
- **`client.stdio` takes a `client.Command`, so every call of it must change.**
  `client.command(executable, arguments)` builds one. `with_environment`,
  `with_max_pending_calls`, `with_connect_timeout` and `with_exit_grace` are
  settings of the command and come before `stdio`. All other setters stay after it:

  ```gleam
  // Before
  client.stdio("my-server", ["--flag"])
  |> client.with_environment([#("TOKEN", token)])
  |> client.with_timeout(duration.seconds(5))

  // After
  client.command("my-server", ["--flag"])
  |> client.with_environment([#("TOKEN", token)])
  |> client.stdio
  |> client.with_timeout(duration.seconds(5))
  ```

  Before, an HTTP or in-process client took these settings too. It ignored the
  limit of pending calls, and `connect` refused the environment. Now neither
  compiles. The
  [migration guide](docs/MIGRATION.md#a-stdio-child-is-described-by-a-command)
  shows what to change.

- **On Linux and macOS a stdio child now ends with its client, and so does
  everything it started.** Before, a program that ignored the end of its input
  kept running after `client.close`, and after the application was killed.
  - After `client.close` the child has 10 seconds to finish. Then it gets `TERM`,
    and 2 seconds later `KILL`. `close` does not wait for this, so a new client
    can overlap with the old child for about 13 seconds.
  - `close` returns when Relay has told the launcher of the child. That takes a
    few milliseconds, or up to about five seconds when the system can start no
    program.
  - **If your server needs longer to finish, raise the time:**

    ```gleam
    client.command("my-server", [])
    |> client.with_exit_grace(duration.seconds(60))
    |> client.stdio
    ```

  - When a child exits by itself, what it left running is ended too. A program
    that must live on has to leave the process group, as a daemon does.
  - Relay starts the child through a small fixed `/bin/sh` script, never reading
    the command as shell text. Each child has four small helper
    processes and sees the extra variables `PWD`, `SHLVL` and, on some systems,
    `_`.
  - An executable text file without a `#!` line now runs as a shell script.
    Before, it could not be started.
  - On Windows, and without `/bin/sh` or `sleep`, none of this applies: the
    program is started by itself, as before.

## 0.6.0

### Changed

- **Relay requires JSON Blueprint 5.** An application that writes
  its own codecs converts them: a record opens with `use <- codec.record` and
  ends in `codec.build`, where it ended in `codec.success`. The input of a tool
  without arguments was `codec.success(Nil)` and is now
  `codec.record(fn() { codec.build(fn(_) { Nil }) })`. See JSON Blueprint's
  [migration guide](https://github.com/gleam-dream/json_blueprint/blob/main/docs/MIGRATION.md#from-4x-to-50).
  Relay's own functions and types, and what it sends, are the same.

- **`client.Reason` has two new reasons, which say that the client itself has
  ended.** `is_retryable` is `False` for both, so a loop that asks it stops.
  Such a loop used to run without a pause, tens of thousands of times a second.
  - `DeadlinePassed(evidence)`: the view's own `with_deadline` has passed. It
    used to be `TimedOut`, which now means only a time limit of the
    configuration. When both fall on the same moment, it is `DeadlinePassed`.
  - `ClientClosed(evidence)`: the client was closed, or its stdio child, its
    in-process runtime or its own connection pool is gone, or the process that
    connected it crashed. Over HTTP, that process returning also closes the
    client. It used to be `ConnectionClosed`, or `Cancelled` for a call or an
    opening `listen` that `client.close` ended.

  A match on `TimedOut`, `ConnectionClosed` or `Cancelled` for these cases still
  compiles, and now falls to its `_` arm. The
  [migration guide](docs/MIGRATION.md#a-client-that-has-ended-has-its-own-reasons)
  shows what to change.

- With your own HTTP Gun client (`client.with_http_client`), a call or a stream
  that was open when that client stopped or restarted now fails with
  `ConnectionClosed(MaybeSent)`. It used to be `Cancelled(MaybeSent)`, which is
  never retryable, although the next call can succeed.

- **`is_retryable` is `False` for `Refused`,** also for an idempotent call. The
  HTTP client's own destination policy refused the host, or the signer of its
  client certificate did not sign. It used to be `True`. A later attempt may
  succeed when the host's name resolves to another address or the signer can be
  reached again: match `Refused` to try again in that case.

- **For readers of logs and stored records:** `client.name` returns the new
  identifiers `deadline_passed.*` and `client_closed.*`, each with `not_sent`,
  `maybe_sent` or `completed`. A filter on `timed_out.*`, `connection_closed.*`
  or `cancelled.*` no longer finds these failures. `client.describe_error` has a
  new text for each. `client.kind` stays `Timeout` for a passed deadline. For a
  closed client it is `Unreachable`, also for a call that `client.close` ended,
  which was a `Cancellation`.

- **`tool.with_input_schema` now panics when the schema holds an `x-mcp-header`
  annotation that MCP does not allow.** The message names the tool and the
  reason. The error used to show only over HTTP: the client hid the tool, or the
  call was refused. **A tool that you use only over stdio or in process stops
  too, although it worked until now.** The next entry lists what is invalid. The
  [migration guide](docs/MIGRATION.md#an-invalid-header-annotation-stops-the-definition)
  shows what to change.

- **Over HTTP, `list_tools` now hides tools with invalid `x-mcp-header`
  annotations, so a tool may disappear after you upgrade.** MCP 2026-07-28
  requires a client to leave these tools out. `call_discovered` refuses such a
  tool with `InvalidArguments` before sending anything. The new event
  `telemetry.client_tool_hidden_event` reports each hidden tool of each listing,
  with its name and the reason. `list_raw(client, "tools/list", "tools")` still
  shows the tool. Correct the annotation on the server. An annotation is invalid
  when:
  - its value is not a string, is empty, or is not an HTTP header name;
  - two properties use the same name, ignoring case;
  - its property states a type other than string, integer or boolean. A
    `number` is invalid. `null` is allowed beside a valid type, as in
    `["string", "null"]`, but not alone;
  - it is not on a property reached from the root through `properties` alone,
    for example inside `items`, `anyOf` or `$defs`.

  Stdio and in-process clients ignore these annotations, as before.

- Over HTTP, an annotated argument that is not a string, boolean, integer or
  null is refused with `InvalidArguments` before sending. Such a call does not
  emit `telemetry.client_call_event`, like other calls with invalid arguments.

- An in-process call is cancelled when its caller exits, as on stdio. A listen
  stream is cancelled when the process that opened it exits, on stdio and in
  process.
- `next_notification` on a stream of an exited stdio child fails with
  `ClientClosed(Completed)` instead of returning `Ok(None)`. A stream that
  the application closed reports `ConnectionClosed(Completed)`; it used to say
  `NotSent`.
- **A stdio call that times out no longer closes the child.** Only that call
  ends, and the server is told. A child that hangs stays running, and
  each call waits out its own timeout. `client.close` closes the child's pipes
  but does not kill it. The same holds for a listen that times out before its
  acknowledgement.
- Each stdio or in-process listen stream keeps up to 256 unread notifications.
  One more ends that stream alone, with `MalformedResponse` after its reader
  took the 256. Before, all streams of a child shared one buffer: overflowing it
  closed the child during a call, and lost notifications without an error
  otherwise.
- A stdio response that names no open request is dropped. It used to fail the
  call in flight and close the child.
- After a stdio child exits, a stream first returns its unread notifications and
  then reports its end.
- Output of a stdio child that is not MCP closes the connection at once, also
  while no call is running. A call in progress fails with `MalformedResponse`, as
  before. Later calls fail with `ClientClosed(NotSent)`, and the new event
  `telemetry.client_output_rejected_event` names the reason.
- Listens that wait behind a stdio call count against `with_max_pending_calls`.
  One more fails with `TooManyPendingCalls`; before, only calls counted.
- A stdio or in-process stream ends at its view's deadline even when nobody reads
  it. A second read after that deadline fails with `ConnectionClosed(Completed)`;
  it used to say `TimedOut(MaybeSent)`.
- A stream that has ended keeps up to 256 unread notifications until it is read
  to its end or closed, or its caller exits. Stdio does not limit how many such
  streams a client keeps.
- A stdio call or listen that still waits for its turn at `client.close` fails
  with `ClientClosed(NotSent)`. It used to say `Cancelled(MaybeSent)`.
- A stdio listen that waits for its acknowledgement no longer holds up calls.

### Fixed

- Large messages that arrive in many pieces no longer cost time that grows with
  the square of their size. On one machine a structured answer of 10 MB took
  3 s over HTTP and 9 s over stdio, and now takes 0.2 s. A stdio server and the
  HTTP request reader gain too.
- A message with a number that fits no float, such as `1e400`, is answered with
  a parse error, and over HTTP with status 400. It used to stop a stdio server,
  or a runtime fed through `runtime.send_frame`, with every call in progress.
  Over HTTP it crashed only its own request. Arguments of a `tools/call` keep
  such numbers, as before.

- The HTTP server no longer answers a call with a progress notification and
  status 200. When a buffered call ends without its response, for example
  because the output exceeded `with_max_response_bytes`, the client now
  receives 504.

- The HTTP server checks every `Mcp-Param-*` header against its argument.
  Integer, boolean and null arguments with correct headers are no longer
  refused with 400, and a missing or different header for a nested property is
  no longer accepted.

- Over HTTP, `client.call` and `call_discovered` send the `Mcp-Param-*`
  headers of annotated arguments, which MCP 2026-07-28 requires. Servers that
  check them refused these calls before. An annotated integer outside
  -(2^53 - 1) to 2^53 - 1 is refused with `InvalidArguments` before sending.

- A stdio or in-process call after `close` fails at once with
  `ClientClosed(NotSent)`. It used to wait for its timeout on stdio and to
  crash the caller in process.
- When the process that connected an HTTP client returns without `client.close`,
  the connection pool that Relay started now stops. It used to run until the
  node stopped.
- Over HTTP, a request above 1 MiB fails with `InvalidArguments` and `NotSent`.
  It used to fail with `ResponseTooLarge`, although nothing was sent. HTTP Gun
  sets this limit; raise it with a client of your own and
  `client.with_http_client`. Headers above its limits fail with
  `InvalidConfig(Headers)`.
- An in-process call is limited only by the client's timeout and deadline. It
  used to fail after 30 seconds with an internal error, whatever the timeout.
- A call or listen whose view was already cancelled, or whose deadline had
  passed, starts nothing on any transport and reports `NotSent`. In process it
  used to start the handler.
- A `listen` over HTTP whose response ends before its first event fails with
  `ConnectionClosed(MaybeSent)`, as on stdio and in process. It used to say
  `Completed`, although the server had confirmed nothing. `is_retryable` with
  `idempotent: True` is now `True` for it.
- An in-process call beyond 100 open calls and streams fails with
  `TooManyPendingCalls(100)`. It used to say `ConnectionClosed(NotSent)`.
- Reading a stdio or in-process listen stream ends it when its view is cancelled
  or its deadline has passed.
- Notifications that arrive late for a closed stdio stream are dropped. They
  could overflow the buffers and end the connection.
- A stdio listen that the server refuses reports the server's error. It used to
  wait for its timeout and then close the child.
- A `next_notification` that ran out during a stdio call no longer takes a later
  notification with it, and it returns on time.
- A stdio child that stops reading no longer holds up what it sends itself. The
  request behind a full pipe is not sent, and reports `NotSent` when its time runs
  out. Before, each such request was queued in memory, and `client.close` left a
  process behind until the child read again.
- A stdio child that exits without reading a large request fails that call at
  once. The call used to wait for its timeout.
- Closing many stdio streams at once no longer makes the next call fail with
  `TooManyPendingCalls`.
- In-process calls no longer leave a message in the mailbox of their caller.
- An in-process call or listen keeps its deadline while a
  `server.with_tool_access` callback is slow. It used to wait for the callback.
- Reading an in-process stream after `close_subscription` fails with
  `ConnectionClosed(Completed)` instead of returning `Ok(None)`.
- A server at its exchange limit still accepts `notifications/cancelled`.
- The HTTP server reads the whole `Host` header with the parser it uses for
  `Origin`. It refuses text after a bracketed address, such as
  `[::1].evil.example`, a bracketed name, such as `[localhost]`, a port of more than
  five digits or above 65535, and an IPv6 address without brackets. A listener started with
  `http.start` used to check only the part before the first colon, so it accepted
  `localhost:80.evil.example`.
- A listener bound to an IPv6 address, such as `::1`, answers requests to its own
  address. It used to refuse them with 403.
- A mounted handler checks the `Host` header, and `request.host` only when there
  is no such header. It refuses a request with more than one.
