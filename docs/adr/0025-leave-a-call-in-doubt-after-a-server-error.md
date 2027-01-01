# Leave a call in doubt after a server error

<a id="adr-0025"></a>

## Context

A gateway between a client and an MCP server answers 504 when it stops waiting, and 502 when it loses the server's answer. In both cases the server may have run the tool. Relay read every HTTP status as an answer of the server: the evidence was `Completed`, and `is_retryable` was `False` also for an idempotent operation. A program that holds only `MaybeSent` calls for reconciliation recorded a call as failed that had taken effect.

Relay's own endpoint has the same case: it answers 504 when output ends without a response, which can be after the tool ran. A mounted endpoint that stopped or died during a call answered 499 or 503 after the tool had started.

## Decision

- An HTTP status of 500 or more that carries no JSON-RPC answer is `MaybeSent`, and `is_retryable` follows the caller's promise of idempotence.
- 501, 503 and 505 stay `Completed`. They refuse the request instead of reporting a failure of the work. 503 stays retryable, and 501 and 505 stay final.
- A JSON-RPC error in the body decides whatever the status is. It is the MCP server's own answer, so it is `Completed`.
- A JSON-RPC result with a server-error status contradicts itself. The client does not return the result, as before, and the status alone decides: the call is in doubt, except after 501, 503 and 505.
- Relay's endpoint answers 503 only to a request that it refuses before the tool starts. When a mounted endpoint stops or dies during a call, it answers 500. Relay's own listener cuts the request off without an answer when it stops, which a client reports as a lost connection.
- One private function gives the evidence of a status to both `evidence` and `is_retryable`, so that the two cannot disagree.

## Alternatives

- **Only 502 and 504.** Rejected. A crash behind a 500 and a vendor's own status, such as 524, leave the same doubt.
- **An `Evidence` argument on `HttpStatus`, as on `TimedOut`.** Rejected. The status decides the evidence, so the argument could only repeat it or contradict it.

## Consequences

- The kind stays `Rejected` and the stored name stays `http_status.504`. The compiler does not show the change.
- A tool call that is not idempotent and meets a server error now waits for reconciliation in a program that treats `MaybeSent` so.
- `is_retryable` advises; Relay does not send a call again. A loop that follows it now also repeats an idempotent call after a server error, so the loop needs its own limit of attempts. 501 and 505 are not retryable, for an idempotent call either.

## Verification

`test/relay/client_gateway_test.gleam` calls through a gateway that answers in place of the server, holds a JSON-RPC error and a result with a server-error status apart, and checks the statuses that refuse a request. `test/relay/http_test.gleam` stops an endpoint, and lets one die, while a tool runs.
