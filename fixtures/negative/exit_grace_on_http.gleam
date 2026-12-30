// Negative fixture: a client configuration takes no exit grace, because only a
// stdio child has one.
import gleam/result
import gleam/time/duration
import relay/client

pub fn invalid() -> Result(client.Command, client.Error) {
  use endpoint <- result.map(client.endpoint("https://mcp.example.com/mcp"))
  let config = client.http(endpoint)
  client.with_exit_grace(config, duration.seconds(60))
}
