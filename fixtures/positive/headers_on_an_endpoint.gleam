import gleam/result
import relay/client

pub fn valid() -> Result(client.Config, client.Error) {
  use endpoint <- result.map(client.endpoint("https://mcp.example.com/mcp"))
  endpoint
  |> client.with_headers(fn() { [#("authorization", "Bearer token")] })
  |> client.http
}
