// Negative fixture: a client configuration takes no request headers, because
// only an HTTP endpoint has them. A stdio child would never see them.
import relay/client

pub fn invalid() -> client.Config {
  let config = client.stdio(client.command("my-server", []))
  client.with_headers(config, fn() { [#("authorization", "Bearer token")] })
}
