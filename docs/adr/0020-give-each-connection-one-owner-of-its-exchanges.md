# Give each connection one owner of its exchanges

<a id="adr-0020"></a>

## Decision

One process owns every call and listen stream of a stdio child or an
in-process runtime. It keeps a table of exchanges, and each event is one step
on that table: a request, a frame, a refusal, a deadline, a cancellation, the
exit of a caller, or the loss of the peer. The owner never waits for the peer:
writing a request returns nothing, and an in-process runtime that does not admit
it says so with an event. Access callbacks of the application run in that
runtime, so a slow one delays only the requests behind it. The owner keeps all
deadlines, and a caller stops only on the owner's answer or exit.

Where an exchange is in the table says whether its request was sent. A request
that still waits for its turn ends as not sent, whatever ended it.

On stdio a turn comes when no call is in flight and the pipe has taken the
request before. A writer process of its own sends to the child. Only that one
waits when the child does not read, so the process that owns the port still
passes on what the child sends, and still closes the port.

Three rules follow for a client:

1. Each stream keeps up to 256 unread notifications of its own. One more ends
   that stream alone: the peer is told, the reader first gets the 256, and
   then `MalformedResponse` with a text that names the bound.
2. A frame that names no open exchange is dropped, whether it is an answer or a
   notification.
3. A call or an opening listen whose time runs out ends only itself. The peer
   gets the cancellation and the child stays.

Output that is not valid JSON-RPC, a response id that is not a string, and a
frame past the byte limit still close the child, because nothing after them on
the pipe can be trusted. A call in flight reports why. Later calls were never
sent and say only that; the event `[relay, client, output_rejected]` names the
reason in every case.

This supersedes the decision in
[ADR 0006](0006-own-subscription-activation-and-listener-shutdown.md) that a
buffer overflow closes the retained child. The rest of ADR 0006 stands.

## Rationale

The stdio owner ran one exchange at a time inside nested receive loops.
Everything that arrived meanwhile needed a queue, a replay or a buffer that all
streams shared, and what happened depended on who was waiting:

- Past the shared bound, a call failed and the child was closed; while the
  client was idle, notifications were lost without a word.
- A timed-out call closed the child, unless somebody was reading a stream.
- A wait that ran out during a long call was answered later, with a
  notification that nobody received.
- A listen refused with an error was not recognized and waited for its timeout.

With a table, a late answer and a wrong id are the same case: neither names an
exchange. The owner needs no list of ids that were given up, and no bound on
one. `ToolsListChanged` and its siblings only say "look again", so listening
again after an overflow loses nothing.

## Consequences

- A server that answers with a wrong id is noticed when the call times out, and
  not at once.
- A child that hangs is not closed for the caller, and each call waits out its
  own timeout. `client.close` closes the child's pipes but does not kill it.
- Memory is bounded for each stream, not for each client.
- A child that stops reading holds one request in the pipe, however many calls
  time out. Turning off the busy limits of the port would also keep its owner
  free, but then the bytes of every timed-out call would add up there.
- Notifications that were unread when the child exited are still delivered,
  before the stream reports its end.
- On stdio one call is in flight at a time, as before. It holds up the calls and
  the listens behind it, and both count against `with_max_pending_calls`. An
  opening listen holds up nothing.
- A stream ends at its view's deadline even when nobody reads it. A cancelled
  token is noticed only by a call that waits or reads, because HTTP Gun's token
  has nothing to wait on.
- HTTP stays apart: each request has its own connection, which HTTP Gun and the
  caller already own.

## Verification

- `stream_keeps_256_unread_notifications_test` and
  `stream_past_its_bound_ends_alone_test` cover both sides of the bound.
- `frames_that_name_no_exchange_are_dropped_test` sends a stray answer and 300
  notifications without a stream before each answer.
- `full_pipe_does_not_hold_what_the_child_sends_test`,
  `request_behind_a_full_pipe_is_not_sent_test` and
  `close_leaves_no_process_behind_a_full_pipe_test` use a child that stops
  reading.
- `timed_out_call_ends_only_itself_test` and
  `timed_out_listen_ends_only_itself_test` see the child read the cancellation
  and answer the next call.
- `notification_after_a_wait_ran_out_is_kept_test` and
  `refused_listen_reports_the_servers_error_test` cover the two lost answers.
- `in_process_slow_access_policy_holds_nobody_else_test` blocks the access policy
  for longer than a read and a call may take.
- `invalid_output_before_the_first_call_sends_nothing_test` checks the evidence
  and the event.
- `in_process_calls_leave_nothing_in_the_callers_mailbox_test` counts what 100
  calls and a timed-out one leave behind.
- An in-process client has no public way to send 257 notifications, so the
  stream bound is tested over stdio. Both use the same owner.
