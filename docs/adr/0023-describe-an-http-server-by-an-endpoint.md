# Describe an HTTP server by an endpoint

<a id="adr-0023"></a>

## Decision

`client.endpoint(url)` describes an MCP server on HTTP, as `client.command` does
a stdio child. `client.http` turns the endpoint into a client configuration. The
settings that only HTTP has belong to the endpoint: the request headers, the
permission to send them in plaintext, the lifetime of a listen stream and the
HTTP client. A stdio or in-process configuration cannot be given them.

An endpoint has one HTTP client. It is `Own`, with the settings of the client
that Relay starts, or `Lent`, a client of the application. The connect timeout
and the CA certificate file are fields of `Own`, so they cannot stand beside a
lent client. The time to start a stdio child is a setting of the command.

A client view only gets narrower. Of several deadlines the earliest applies, and
each cancellation token stays in force. The limits of a lent client apply beside
those of the Relay view.

## Rationale

A setting that has no effect and says nothing is worse than a missing one.
Relay took request headers for a stdio child and never sent them, so an
application could believe that its token was in use. With a lent client it
dropped a CA certificate file and a connect timeout. For a CA certificate file on
a stdio client `connect` returned an error, which only shows when it runs.

[ADR 0022](0022-end-a-stdio-child-with-its-client.md) already gave a stdio child
a description of its own. HTTP had none, so the shared configuration held its
settings.

A library that receives a client can set its own deadline and token. It must not
remove the application's by doing so. HTTP Gun has the same rule for its views.

## Rejected

- Let `connect` refuse each setting that does not fit. The error appears only
  when the program runs, and each new setting needs its own check.
- Let `Own` take the whole configuration of HTTP Gun. An application that needs
  more than these two settings can lend a client, so this would be a second way
  to say the same.
- A type parameter on `Config` that names the transport. Every function that
  takes a configuration would carry it, for settings that few of them touch.

## Consequences

- An application that sets a CA certificate file also states the connect timeout.
- A view cannot get a later deadline or lose a token. Code that needs that starts
  from the client it had before.
- The compiler does not find code that relied on replacing a deadline or a token.

## Verification

- The compile fixture `headers_on_a_config` shows that a stdio configuration takes
  no request headers, and `exit_grace_on_http` that an HTTP one takes no exit
  grace.
- `a_view_keeps_the_limits_it_already_has_test` sets two deadlines in both orders
  and cancels the first of two tokens, on each transport.
- `a_lent_client_keeps_its_own_limits_test` ends a call by the deadline and a
  stream by the token of the application's HTTP Gun client, while the Relay view
  has a later deadline and another token.
- `invalid_configuration_fails_before_transport_start_test` and
  `configured_http_lifecycle_test` cover the values that `connect` refuses.
