# Changelog

This file starts after Relay 0.5.1. For earlier versions, see the
[migration guide](docs/MIGRATION.md) and the Git history.

## Unreleased

### Fixed

- The HTTP server no longer answers a call with a progress notification and
  status 200. When a buffered call ends without its response, for example
  because the output exceeded `with_max_response_bytes`, the client now
  receives 504.

- The HTTP server checks every `Mcp-Param-*` header against its argument.
  Integer, boolean and null arguments with correct headers are no longer
  refused with 400, and a missing or different header for a nested property is
  no longer accepted.
