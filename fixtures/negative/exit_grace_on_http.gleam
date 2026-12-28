// Negative fixture: a client configuration takes no exit grace, because only a
// stdio child has one.
import gleam/result
import gleam/time/duration
import relay/client

pub fn invalid() -> Result(client.Command, client.Error) {
  use config <- result.map(client.http("https://mcp.example.com/mcp"))
  client.with_exit_grace(config, duration.seconds(60))
}
