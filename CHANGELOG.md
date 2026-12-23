# Changelog

This file starts after Relay 0.5.1. For earlier versions, see the
[migration guide](docs/MIGRATION.md) and the Git history.

## Unreleased

### Changed

- An in-process call or listen stream whose caller exits is cancelled, as on
  stdio.
- `next_notification` on a stream of an exited stdio child fails with
  `ConnectionClosed` instead of returning `Ok(None)`.

### Fixed

- The HTTP server no longer answers a call with a progress notification and
  status 200. When a buffered call ends without its response, for example
  because the output exceeded `with_max_response_bytes`, the client now
  receives 504.

- A stdio or in-process call after `close` fails at once with
  `ConnectionClosed(NotSent)`. It used to wait for its timeout on stdio and to
  crash the caller in process.
- An in-process call is limited only by the client's timeout and deadline. It
  used to fail after 30 seconds with an internal error, whatever the timeout.
- A stdio or in-process listen stream ends when its view is cancelled or its
  deadline passes. A listen that is cancelled while it waits for its turn on
  stdio is never sent.
- Notifications that arrive late for a closed stdio stream are dropped. They
  could overflow the buffers and end the connection.
- A server at its exchange limit still accepts `notifications/cancelled`.
- The HTTP server refuses a `Host` with text after a bracketed address, such
  as `[::1].evil.example`.
