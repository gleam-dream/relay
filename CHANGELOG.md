# Changelog

This file starts after Relay 0.5.1. For earlier versions, see the
[migration guide](docs/MIGRATION.md) and the Git history.

## Unreleased

### Added

- `tool.with_parameter_header(at: ["region"], header: "Region")` mirrors one
  argument in an `Mcp-Param-*` header. Before, this took a whole input schema
  written by hand.

### Changed

- **Over HTTP, `list_tools` now hides tools with invalid `x-mcp-header`
  annotations, so a tool may disappear after you upgrade.** Nothing reports
  a hidden tool. `call` and `call_discovered` refuse it with
  `InvalidArguments` before sending anything. MCP 2026-07-28 requires a client
  to leave these tools out. To find one, compare `list_tools` with
  `list_raw(client, "tools/list", "tools")`, then correct the annotation on
  the server. An annotation is invalid when:
  - its value is not a string, is empty, or is not an HTTP header name;
  - two properties use the same name, ignoring case;
  - its property states a type other than string, integer or boolean. A
    `number` is invalid. `null` is allowed beside a valid type, as in
    `["string", "null"]`, but not alone;
  - it is not on a property reached from the root through `properties` alone,
    for example inside `items`, `anyOf` or `$defs`.

  Stdio and in-process clients ignore these annotations, as before.

- Over HTTP, an annotated argument that is not a string, boolean, integer or
  null is refused with `InvalidArguments` before sending.

### Fixed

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
