// Positive control: a stdio child takes an exit grace.
import gleam/time/duration
import relay/client

pub fn valid() -> client.Config {
  client.command("my-server", [])
  |> client.with_exit_grace(duration.seconds(60))
  |> client.stdio
}
