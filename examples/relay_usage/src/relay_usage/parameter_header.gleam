//// Mirror an argument in an HTTP header, so a proxy can route a call without
//// reading its body. The annotation belongs to the definition that server and
//// client share: the client sends the header and the endpoint checks it.
////
//// Run: `gleam run -m relay_usage/parameter_header`

import gleam/int
import gleam/io
import json/blueprint/codec
import relay/client
import relay/http
import relay/server
import relay/tool

/// Calls travel with `Mcp-Param-Region: eu`.
fn stock() -> tool.Definition(String, String) {
  let input = {
    use region <- codec.field("region", codec.string(), get: fn(region) {
      region
    })
    codec.success(region)
  }
  tool.define("stock", input, codec.string())
  |> tool.with_parameter_header(at: ["region"], header: "Region")
}

pub fn run() -> Nil {
  let service =
    server.new([tool.handle(stock(), fn(region) { Ok("stock in " <> region) })])
  let assert Ok(listener) = http.start(http.new(service))
  let url = "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/"
  let assert Ok(config) = client.http(url)
  let assert Ok(peer) = client.connect(config)
  let assert Ok(client.Succeeded("stock in eu", _)) =
    client.call(peer, stock(), "eu")
  client.close(peer)
  http.stop(listener)
}

pub fn main() -> Nil {
  run()
  io.println("parameter header: ok")
}
