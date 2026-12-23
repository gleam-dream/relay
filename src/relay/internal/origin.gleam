//// `Origin` allow-list matching for the HTTP endpoint, and the one parser of
//// `host[:port]`. An origin is the
//// triple of scheme, host and effective port (RFC 6454): a missing port
//// stands for the scheme's default, so `http://localhost` admits
//// `http://localhost:80` but not `http://localhost:3000`.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The origins admitted when the application configures none.
pub fn defaults() -> List(String) {
  ["http://localhost", "http://127.0.0.1", "http://[::1]"]
}

@external(erlang, "relay_url_ffi", "valid_ipv6")
fn valid_ipv6(address: String) -> Bool

@external(erlang, "relay_url_ffi", "loopback_bind_host")
fn loopback_bind_host(host: String) -> Bool

/// The listener's own origins on the bound `port`. A loopback bind admits
/// the bind host and the loopback names; a wildcard bind admits the
/// loopback names; any other bind admits only the bind host.
pub fn listener_origins(host: String, tls: Bool, port: Int) -> List(String) {
  let scheme = case tls {
    True -> "https://"
    False -> "http://"
  }
  let host = string.lowercase(host)
  let loopback = ["localhost", "127.0.0.1", "::1"]
  let hosts = case host {
    "0.0.0.0" | "::" | "0:0:0:0:0:0:0:0" -> loopback
    _ ->
      case loopback_bind_host(host) {
        True -> [host, ..loopback]
        False -> [host]
      }
  }
  hosts
  |> list.unique
  |> list.map(fn(host) {
    scheme <> bracketed(host) <> ":" <> int.to_string(port)
  })
}

/// Whether `origin` names the same scheme, host and effective port as an
/// entry of `allowed`. Matching is case-insensitive.
pub fn allowed(origin: String, allowed: List(String)) -> Bool {
  case parts(string.lowercase(origin)) {
    None -> False
    Some(origin) ->
      list.any(allowed, fn(candidate) {
        parts(string.lowercase(candidate)) == Some(origin)
      })
  }
}

fn parts(origin: String) -> Option(#(String, String, Option(Int))) {
  case string.split(origin, on: "://") {
    [scheme, rest] if scheme != "" && rest != "" ->
      case string.contains(rest, "/"), authority(rest) {
        False, Ok(#(host, port)) ->
          Some(#(scheme, host, option.or(port, default_port(scheme))))
        _, _ -> None
      }
    _ -> None
  }
}

fn default_port(scheme: String) -> Option(Int) {
  case scheme {
    "http" -> Some(80)
    "https" -> Some(443)
    _ -> None
  }
}

/// The host, without brackets, and the explicit port of `host[:port]`. A
/// bracketed host must be an IPv6 address, and only a port may follow it.
pub fn authority(text: String) -> Result(#(String, Option(Int)), Nil) {
  case text {
    "[" <> rest -> {
      use #(host, rest) <- result.try(string.split_once(rest, on: "]"))
      case valid_ipv6(host), rest {
        True, "" -> Ok(#(host, None))
        True, ":" <> port -> port_number(port) |> result.map(pair(host, _))
        _, _ -> Error(Nil)
      }
    }
    _ ->
      case string.split_once(text, on: ":") {
        Ok(#(host, port)) -> port_number(port) |> result.map(pair(host, _))
        Error(Nil) -> Ok(#(text, None))
      }
  }
}

/// A host as it is written in an authority: an IPv6 address in brackets.
pub fn bracketed(host: String) -> String {
  case valid_ipv6(host) {
    True -> "[" <> host <> "]"
    False -> host
  }
}

fn pair(host: String, port: Int) -> #(String, Option(Int)) {
  #(host, Some(port))
}

fn port_number(text: String) -> Result(Int, Nil) {
  case ascii_digits(text), int.parse(text) {
    True, Ok(port) if port <= 65_535 -> Ok(port)
    _, _ -> Error(Nil)
  }
}

fn ascii_digits(text: String) -> Bool {
  text != ""
  && string.length(text) <= 5
  && list.all(string.to_graphemes(text), fn(char) {
    string.contains("0123456789", char)
  })
}
