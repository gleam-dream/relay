# Name the end of a client in the reason

<a id="adr-0021"></a>

## Decision

A `client.Error` says in its reason when the client value itself has ended:
`DeadlinePassed` for the view's own deadline, `Cancelled` for its token, and
`ClientClosed` for a client that was closed, or that lost for good what it
needs: its stdio child, its in-process runtime, the connection pool that Relay
started, or the process that connected it. `is_retryable` is `False` for the three,
whatever the evidence. `TimedOut` and `ConnectionClosed` are left for ends after
which a new call can succeed.

The limit that comes first is chosen when the call begins, together with its
reason. A tie between the view's deadline and a configured timeout is
`DeadlinePassed`, because no later call through that view can succeed.

`Refused` is not retryable either. The HTTP client's own destination policy
refused the host, or the signer of its client certificate did not sign. A policy
does not change by itself, and HTTP Gun gives the same answer. When a name
resolved to a refused address, or the signer could not be reached, a later
attempt may succeed. Relay does not tell those cases apart, and the program
decides whether to try.

`is_retryable` matches every reason by name, without a `_` arm. A new reason does
not compile until its answer is chosen.

## Rationale

`TimedOut(NotSent)` had two causes with opposite answers, and so had
`ConnectionClosed(NotSent)`. `is_retryable` could only see the evidence and said
`True`, so a program that trusted it repeated a call that could never succeed.
Evidence says whether sending again can duplicate an effect. It does not say
whether sending again can succeed.

Other shapes were considered:

- `TimedOut(limit, evidence)` breaks every match on `TimedOut`, and leaves the
  closed client unsolved.
- One reason `ClientEnded(by, evidence)` in place of `Cancelled` breaks every
  match on `Cancelled`, and needs a second type.
- Reporting a passed deadline as `Cancelled` changes no type, but logs then say
  something false.
- Keeping the deadline inside the opaque error gives two errors with the same
  reason different answers.

## Consequences

- The kinds stay `Timeout` for `DeadlinePassed` and `Unreachable` for
  `ClientClosed`, because `kind` is for choosing a status or a message. A retry
  rule built from `kind` and `evidence` still repeats without end, so their
  documentation sends the reader to `is_retryable`.
- A match on `TimedOut`, `ConnectionClosed` or `Cancelled` for one of these ends
  compiles and falls to its `_` arm. The migration guide lists them.
- With an HTTP Gun client from the application, two ends stay retryable. Relay
  cannot read a deadline set on that client. HTTP Gun reports a stopped client
  like one that its supervisor is restarting, so Relay says `ConnectionClosed`.
- A process that connected a client and then returns closes it only over HTTP. A
  stdio or in-process client is linked to that process, and a link does not carry
  a normal exit, so it goes on until `close`.

## Verification

`test/relay/ended_client_test.gleam` repeats calls and listens over HTTP, stdio
and in process for as long as `is_retryable` allows, and counts the attempts.
