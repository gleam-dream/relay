# Let silence end a stream and not a call

<a id="adr-0024"></a>

## Context

HTTP Gun ends a request on which no byte arrives for its idle timeout. Relay did not set that timeout, so its default ended every HTTP call that waited longer for an answer, whatever `client.with_timeout` allowed. A tool that took longer than the idle timeout, and less than the request timeout, failed. Nothing documented it, and a client that Relay starts had no setting for it.

HTTP Gun also reported a deadline and a timeout with one reason. Relay therefore reported a passed deadline of a lent client as `TimedOut`, and `is_retryable` advised calls that could not succeed. HTTP Gun 0.6 names the two apart.

## Decision

- Relay lifts the idle timeout for every request except `listen`. The request timeout and the deadlines bound an ordinary call.
- A `listen` stream keeps the idle timeout of the HTTP client, and `client.with_listen_timeout` documents it.
- `DeadlinePassed` also reports a passed deadline of a lent client.

## Alternatives

- **Lift it for `listen` too.** Rejected. A stream lives long and is quiet by nature. When the network drops its connection without a word, silence is the only sign, and the application would wait for notifications that cannot come. A Relay server sends a keepalive more often than the timeout.
- **Give Relay's own client a setting for it.** Rejected. For a call it would be a second time limit with nothing to add. For a stream, a server that stays silent longer than the default can be reached through a lent client.

## Consequences

- A call to a server that is gone without a word now fails when the request timeout ends, not earlier.
- The idle timeout of a lent client no longer ends ordinary calls.
- Code that expected `TimedOut` for a deadline on its own HTTP Gun client gets `DeadlinePassed`, which is never retryable.

## Verification

`test/relay/ended_client_test.gleam` runs a silent call, a silent `listen` stream and a lent client with a passed deadline against a listener.
