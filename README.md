# Relay

> **Relay 0.3.0 is a breaking release.** Read the [migration guide](https://github.com/gleam-dream/relay/blob/main/docs/MIGRATION.md) before you upgrade from 0.2.
>
> - A stdio server's VM must start with `-noinput`, and `stdio.Config` is a record with `runtime`, `write_timeout` and `max_unframed_bytes` (standard input not yet framed is bounded, 4 MiB by default).
> - A stdio child launched by the client gets an allow-listed environment; add variables with `client.with_environment`.
> - Invalid tool arguments return a tool error (`ToolFailed`) with the failing path instead of JSON-RPC `-32602`; a message your input codec wrote goes only to the `arguments_rejected` telemetry event, never to the caller.
> - Over HTTP, `next_notification`'s `Ok(None)` means only that the wait ended, and a `listen` stream ends at the listen timeout (1 h); ordinary calls keep the 30 s request timeout.
> - `http.stop` returns only after the listening socket has closed.
> - Depend on `json_blueprint >= 3.0.0 and < 4.0.0`; Relay now uses `sinal` 0.2 and `http_gun` 0.4.

[![CI](https://github.com/gleam-dream/relay/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/relay/actions/workflows/ci.yml)
[![relay on Hex](https://img.shields.io/hexpm/v/relay?label=Hex%3A%20relay)](https://hex.pm/packages/relay)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

Relay is a Gleam MCP server and client for Erlang. It implements the frozen MCP `2026-07-28` revision over stdio and Streamable HTTP.

## Capabilities

- Typed tool definitions reused for server declarations, handlers, and client calls. Calls distinguish success, tool refusal, and a request for more input.
- Server resources and URI templates, prompts, completion, and text, image, audio, and resource content.
- HTTP and stdio servers, plus HTTP, stdio, and in-process client connections.
- Client discovery, bounded listings, calls, resource reads, prompt retrieval, completion, and notification subscriptions.
- Live tool registration and notifications to active subscribers when the catalog changes.
- Per-request context and optional bearer resource admission. The application supplies the verifier and chooses how context becomes business policy.
- Deadlines, cancellation, headers, correlation, and optional idempotency keys. Client failures retain evidence about whether a request may have been sent.

## When Relay fits

Use Relay to expose typed Gleam operations to MCP peers or call an MCP server with native Gleam values and explicit failures. Common setups are:

- An HTTP MCP endpoint exposing application operations to an agent or other remote client.
- An endpoint mounted in an existing application router, with each request supplying tenant or caller context and an application-owned verifier when bearer protection is needed.
- A local tool process launched over stdio, or an application that calls an MCP peer over HTTP or stdio.

## Install

Add Relay and JSON Blueprint from Hex; add Sinal or HTTP Gun directly when your application imports their modules or types.

```sh
gleam add relay json_blueprint@4
```

Releases after Relay 0.4 require JSON Blueprint 4.x (`>= 4.0.0 and < 5.0.0`);
Relay 0.3 and 0.4 require JSON Blueprint 3.x (`>= 3.0.0 and < 4.0.0`).
Relay 0.3 requires Sinal 0.2
(`>= 0.2.0 and < 0.3.0`) and HTTP Gun 0.4 (`>= 0.4.0 and < 0.5.0`). From Relay
0.3.1 it also accepts Sinal 0.3 (`>= 0.2.0 and < 0.4.0`); an application on
Sinal 0.3 also needs HTTP Gun 0.4.1 or later, because HTTP Gun 0.4.0 requires
Sinal below 0.3.0. Releases after Relay 0.5 also accept HTTP Gun 0.5
(`>= 0.4.0 and < 0.6.0`).

Use Gleam `>= 1.18.0` with the Erlang target. Commit `gleam.toml` and
`manifest.toml` so builds use the same resolved versions.

## Server flow and ownership

On the server, the transport admits a request to a runtime actor. The actor serializes protocol state through a pure reducer and starts isolated workers for application handlers. HTTP can build request context and ask a verifier before dispatch; stdio trusts its parent process. A stdio server runs in a VM started with `-noinput` (for example `ERL_FLAGS=-noinput`), so that it is the only reader of standard input, and its standard output carries only protocol frames: serving moves logger output and handler `io` output to standard error.

```mermaid
flowchart LR
  App[Application definitions and handlers] --> Catalog[Service catalog]
  Peer[MCP peer] --> Transport[HTTP or stdio transport]
  Catalog --> Runtime[Runtime actor]
  Transport --> Runtime
  Runtime <-->|events and effects| Reducer[Pure reducer]
  Runtime --> Worker[Isolated handler worker]
  Worker --> Runtime
```

## Serve and call a typed tool

This runnable example defines one typed tool and reuses its definition on both sides of a local HTTP round trip.

<!-- prettier-ignore-start -->

<!-- snips: examples/relay_usage/src/relay_usage/serve_and_call.gleam#serve-and-call -->
```gleam
import gleam/int
import gleam/io
import gleam/string
import json/blueprint/codec
import relay/client
import relay/http
import relay/server
import relay/tool

/// One `Definition` holds the input and output codecs used by both the server
/// handler and the client call.
pub fn greet() -> tool.Definition(String, String) {
  let input = {
    use name <- codec.field("name", codec.string(), get: fn(name) { name })
    codec.success(name)
  }
  tool.define("greet", input, codec.string())
  |> tool.with_description("Greets the user by name")
  |> tool.with_read_only_hint(True)
}

/// Binds an ephemeral loopback port, calls the tool and closes everything.
/// Application code handles each `Result` and closes resources it created when
/// a later operation fails.
pub fn serve_and_call() -> Nil {
  let service =
    server.new([tool.handle(greet(), fn(name) { Ok("Hello, " <> name <> "!") })])
  let assert Ok(mcp) = http.start(http.new(service))
  let url = "http://127.0.0.1:" <> int.to_string(http.port(mcp)) <> "/"

  let assert Ok(config) = client.http(url)
  let assert Ok(peer) = client.connect(config)
  let assert Ok(client.Succeeded("Hello, Ada!", _)) =
    client.call(peer, greet(), "Ada")
  client.close(peer)
  http.stop(mcp)
}

```

<!-- prettier-ignore-end -->

## Mount in an application

Use `http.handler` when the host router should own HTTP listening. The [complete example](https://github.com/gleam-dream/relay/blob/main/examples/relay_usage/src/relay_usage/mount.gleam) supplies
the imports and `Tenant` type. It reads a tenant header as example input; derive
trusted tenant authority through your application's authentication and policy. This buffered interface cannot stream progress or observe client disconnects and returns 406 for `subscriptions/listen`; mount `http.mist_handler` when streaming and disconnect cancellation matter. Call `http.stop` when the mounted endpoint shuts down.

<!-- prettier-ignore-start -->

<!-- snips: examples/relay_usage/src/relay_usage/mount.gleam#mount -->
```gleam
pub fn mount(service: server.Server(Tenant)) -> http.Handler(Tenant) {
  let assert Ok(mcp) =
    http.new_with_context(service, fn(req) {
      case request.get_header(req, "x-tenant") {
        Ok(id) -> Ok(Tenant(id))
        Error(Nil) ->
          Error(response.new(400) |> response.set_body(bytes_tree.new()))
      }
    })
    |> http.with_allowed_hosts(["mcp.example.com", "127.0.0.1"])
    |> http.handler
  mcp
}

```

<!-- prettier-ignore-end -->

Requests that carry an `Origin` header must match an entry in `http.with_allowed_origins` by scheme, host and port. An entry without a port stands for the scheme's default, so a browser page served from `http://localhost:3000` needs `"http://localhost:3000"` listed explicitly. The default admits `http://localhost`, `http://127.0.0.1` and `http://[::1]` on port 80, plus, for a listener from `http.start` or `http.supervised`, its own origin on the bound port (the loopback names for a loopback or wildcard bind, and the bind host itself for a specific bind); a mounted handler knows no port, so list the host application's origins. A request carrying more than one `Origin` header is refused when the transport preserves repeated headers; mist 6.0.3 keeps only the last repeated header, so a listener started by Relay checks that last value (browsers never send more than one `Origin`). `Host` values are compared without their port.

For bearer-protected endpoints, see the [protection recipe](https://github.com/gleam-dream/relay/blob/main/examples/relay_usage/src/relay_usage/protect.gleam). Relay checks the verifier's attested resource and scopes and formats challenges and metadata; the verifier owns token authenticity, issuer, and expiry checks.

## Tool codecs and process copies

Write tool input and output codecs by the
[JSON Blueprint codec practice](https://github.com/gleam-dream/json_blueprint/blob/main/docs/CODEC-PRACTICE.md).
This section states only what Relay copies between processes.

- An HTTP endpoint (`http.handler`, `http.start`, `http.supervised`) and a
  stdio server (`stdio.serve`) hold the server, with every tool's codecs and
  handler closures, once in `persistent_term`. Requests, request runtimes and
  invocation workers read it there without copying it.
- Other connection runtimes (`runtime.start`, `runtime.supervised`,
  `client.in_process`, `testing.connect`) keep the server on their own heap.
  Each call copies the one tool it runs into its worker, never the rest of
  the catalog.
- Per HTTP request Relay copies the request body, the endpoint's request
  settings and the context your `new_with_context` or `new_protected` builder
  returns. Per tool call it copies the call's arguments and that context into
  a fresh worker. Keep catalogues, clients and codecs out of the context.
- `register_tool` on an endpoint or stdio server holds a new snapshot and
  frees the old one, which makes every process on the node check its heap.
  Register tools rarely, never per request.
- `client.call` encodes and decodes in the calling process; Relay sends no
  `Definition` or codec to another process.

`test/relay/copy_cost_test.gleam` bounds what one request and one call copy.

## Limits to plan for

- Only MCP `2026-07-28` is implemented. Legacy `2025-11-25` sessions, MCP client OAuth flows, tasks, resource-read continuation, and `logging/setLevel` are not implemented.
- Tool input schemas use Blueprint's finite admitted profile. Unsupported schemas are reported explicitly; Relay does not claim to accept every valid JSON Schema.
- Stdio provides no bearer authorization. Run it under a trusted parent process.
- A stdio child launched with `client.stdio` does not inherit the application's environment: it gets `HOME`, `LOGNAME`, `PATH`, `SHELL`, `TERM` and `USER` (on Windows, `APPDATA`, `HOMEDRIVE`, `HOMEPATH`, `LOCALAPPDATA`, `PATH`, `PROCESSOR_ARCHITECTURE`, `SYSTEMDRIVE`, `SYSTEMROOT`, `TEMP`, `USERNAME`, `USERPROFILE` and `PROGRAMFILES`, matched without regard to case), plus the variables passed to `client.with_environment`. The allow-list holds against the environment at launch, not against an `os:putenv` that another process in the same VM makes while the child launches.
- On Linux and macOS a stdio child ends with its client, and so does what it started: after `client.close`, and also when the application is killed. It gets 10 seconds to finish (`client.with_exit_grace`). Relay starts it through a small `/bin/sh` script with three or four helper processes. On Windows only the input of the child ends.
- A client error with `MaybeSent` evidence means the operation may have run. Relay never retries automatically and does not provide durable idempotency receipts; the application owns retry and reconciliation policy.
- The built-in resource-template matcher supports one simple `{name}` variable per segment. Use `resources.template_with_matcher` for other patterns.

## Learn more

- [Migrating from 0.2 to 0.3](https://github.com/gleam-dream/relay/blob/main/docs/MIGRATION.md)
- [Runnable usage recipes](https://github.com/gleam-dream/relay/blob/main/examples/relay_usage/README.md)
- [Public API modules](https://github.com/gleam-dream/relay/tree/main/src/relay): `tool`, `server`, `http`, `stdio`, `client`, and `authorization`
- [Design and contracts](https://github.com/gleam-dream/relay/blob/main/docs/design/design-layer.pdf)
- [Protocol and conformance evidence, including its limits](https://github.com/gleam-dream/relay/blob/main/docs/ORACLE.md)
