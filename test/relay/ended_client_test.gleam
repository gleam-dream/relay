//// A client value ends when its view's deadline passes, its token is cancelled,
//// or the client is closed. A program that repeats a call for as long as
//// `is_retryable` allows must stop there, on every transport.

import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/time/duration
import http_gun/cancellation
import http_gun/deadline
import json/blueprint/codec
import relay/client
import relay/http
import relay/server
import relay/subscriptions
import relay/testing
import relay/tool

/// Enough attempts to show that a loop goes on.
const most = 4

/// The handler of the listener and the runtime takes 1.5 s. The scripted child
/// never answers a call of this name.
fn slow() -> tool.Definition(Int, String) {
  let input = {
    use value <- codec.field("ms", codec.int(), get: fn(value) { value })
    codec.success(value)
  }
  tool.define("keep", input, codec.string())
}

fn slow_server() -> server.Server(Nil) {
  server.new([
    tool.handle(slow(), fn(ms) {
      process.sleep(ms)
      Ok("done")
    }),
  ])
}

type Transport {
  Transport(name: String, connect: fn() -> client.Client)
}

/// Runs `test_with` for each transport.
fn on_each_transport(test_with: fn(Transport) -> Nil) -> Nil {
  use config <- with_http
  list.each(
    [
      Transport("http", fn() {
        let assert Ok(peer) = client.connect(config)
        peer
      }),
      Transport("in process", fn() { testing.connect(slow_server(), Nil) }),
      Transport("stdio", fn() {
        let assert Ok(peer) =
          client.stdio("python3", ["test/fixtures/stdio/scripted-peer.py"])
          |> client.connect
        peer
      }),
    ],
    test_with,
  )
}

fn with_http(run: fn(client.Config) -> Nil) -> Nil {
  let assert Ok(listener) = http.start(http.new(slow_server()))
  let assert Ok(config) =
    client.http(
      "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/",
    )
  run(config)
  http.stop(listener)
}

/// The reason of every attempt of a program that tries again for as long as
/// `is_retryable` allows, at most `most` times.
fn attempts(
  operation: fn() -> Result(a, client.Error),
  idempotent: Bool,
) -> List(client.Reason) {
  attempt(operation, idempotent, most)
}

fn attempt(
  operation: fn() -> Result(a, client.Error),
  idempotent: Bool,
  left: Int,
) -> List(client.Reason) {
  case left, operation() {
    0, _ | _, Ok(_) -> []
    _, Error(error) -> [
      client.reason(error),
      ..case client.is_retryable(error, idempotent:) {
        True -> attempt(operation, idempotent, left - 1)
        False -> []
      }
    ]
  }
}

fn listen(peer: client.Client) -> Result(client.Subscription, client.Error) {
  client.listen(peer, [subscriptions.ToolsListChanged])
}

/// Opens a stream and reads it to its end.
fn follow(peer: client.Client) -> Result(Nil, client.Error) {
  case listen(peer) {
    Ok(stream) -> Error(end_of(stream))
    Error(error) -> Error(error)
  }
}

fn end_of(stream: client.Subscription) -> client.Error {
  case client.next_notification(stream, duration.seconds(2)) {
    Ok(_) -> end_of(stream)
    Error(error) -> error
  }
}

/// An ordinary call and a listen, each repeated as `is_retryable` allows, end
/// after one attempt with this reason.
fn stops_at_once(peer: client.Client, name: String, ended: client.Reason) {
  use idempotent <- list.each([True, False])
  assert attempts(fn() { client.discover(peer) }, idempotent) == [ended] as name
  assert attempts(fn() { listen(peer) }, idempotent) == [ended] as name
}

pub fn loop_through_a_view_whose_deadline_passed_stops_test() {
  use transport <- on_each_transport
  let peer = transport.connect()
  client.with_deadline(peer, deadline.after(duration.milliseconds(0)))
  |> stops_at_once(transport.name, client.DeadlinePassed(client.NotSent))
  client.close(peer)
}

pub fn loop_through_a_closed_client_stops_test() {
  use transport <- on_each_transport
  let peer = transport.connect()
  client.close(peer)
  stops_at_once(peer, transport.name, client.ClientClosed(client.NotSent))
}

pub fn loop_through_a_cancelled_view_stops_test() {
  use transport <- on_each_transport
  let peer = transport.connect()
  use token <- cancellation.with_token
  cancellation.cancel(token)
  client.with_cancellation(peer, token)
  |> stops_at_once(transport.name, client.Cancelled(client.NotSent))
  client.close(peer)
}

pub fn loop_through_a_client_whose_child_exited_stops_test() {
  let assert Ok(peer) =
    client.stdio("/bin/sh", ["-c", "read line; exit 0"]) |> client.connect
  // The child exits during this call, so the server may have acted on it.
  assert attempts(fn() { client.discover(peer) }, True)
    == [client.ClientClosed(client.MaybeSent)]
  stops_at_once(peer, "exited child", client.ClientClosed(client.NotSent))
  client.close(peer)
}

pub fn deadline_that_passes_during_a_call_or_a_stream_stops_the_loop_test() {
  use transport <- on_each_transport
  let peer = transport.connect()
  // The first request starts what the transport needs, which must not cost the
  // views their time. The scripted child answers no discovery.
  let assert Ok(first) = listen(peer)
  client.close_subscription(first)
  let view = fn() {
    client.with_deadline(peer, deadline.after(duration.milliseconds(300)))
  }
  let ended = [client.DeadlinePassed(client.MaybeSent)]
  let short = view()
  assert attempts(fn() { client.call(short, slow(), 1500) }, True) == ended
    as transport.name
  let short = view()
  assert attempts(fn() { follow(short) }, True) == ended as transport.name
  client.close(peer)
}

pub fn listen_timeout_reopens_the_stream_test() {
  use config <- with_http
  let assert Ok(peer) =
    config
    |> client.with_listen_timeout(duration.milliseconds(200))
    |> client.connect
  let assert Ok(_) = client.discover(peer)
  let ended = list.repeat(client.TimedOut(client.MaybeSent), most)
  assert attempts(fn() { follow(peer) }, True) == ended
  // A view that allows more time changes nothing.
  let view = client.with_deadline(peer, deadline.after(duration.seconds(60)))
  assert attempts(fn() { follow(view) }, True) == ended
  client.close(peer)
}

pub fn reason_names_the_limit_that_ended_the_call_test() {
  use config <- with_http
  let limited = fn(config, timeout, left) {
    let assert Ok(peer) =
      config
      |> client.with_timeout(duration.milliseconds(timeout))
      |> client.connect
    let assert Error(error) =
      client.with_deadline(peer, deadline.after(duration.milliseconds(left)))
      |> client.call(slow(), 1500)
    client.close(peer)
    client.reason(error)
  }
  use config <- list.each([config, client.in_process(slow_server(), Nil)])
  assert limited(config, 300, 5000) == client.TimedOut(client.MaybeSent)
  assert limited(config, 5000, 300) == client.DeadlinePassed(client.MaybeSent)
  // Both limits at the same moment: no later call can succeed.
  assert limited(config, 300, 300) == client.DeadlinePassed(client.MaybeSent)
}

// HTTP Gun may tell the reader that its client stopped before the owner of the
// request hears of it, so this runs many times.
pub fn http_stream_of_a_closed_client_says_so_test() {
  use config <- with_http
  use _ <- list.each(list.repeat(Nil, 50))
  let assert Ok(peer) = client.connect(config)
  let assert Ok(stream) = listen(peer)
  let _ = process.spawn(fn() { client.close(peer) })
  let error = end_of(stream)
  assert client.reason(error) == client.ClientClosed(client.MaybeSent)
}

pub fn client_whose_connecting_process_exited_is_closed_test() {
  use config <- with_http
  let peers = process.new_subject()
  let connector =
    process.spawn_unlinked(fn() {
      let assert Ok(peer) = client.connect(config)
      process.send(peers, peer)
      process.sleep_forever()
    })
  let assert Ok(peer) = process.receive(peers, 2000)
  process.kill(connector)
  process.sleep(200)
  stops_at_once(peer, "no connector", client.ClientClosed(client.NotSent))
}

// The request's timeout bounds only the opening of a stream.
pub fn stream_that_outlives_the_timeout_ends_by_its_deadline_test() {
  use config <- with_http
  use config <- list.each([config, client.in_process(slow_server(), Nil)])
  let assert Ok(peer) =
    config
    |> client.with_timeout(duration.milliseconds(500))
    |> client.connect
  let assert Ok(_) = client.discover(peer)
  let assert Error(error) =
    client.with_deadline(peer, deadline.after(duration.milliseconds(900)))
    |> follow
  assert client.reason(error) == client.DeadlinePassed(client.MaybeSent)
  client.close(peer)
}

pub fn http_call_that_ends_while_its_headers_are_computed_is_not_sent_test() {
  use config <- with_http
  let blocked = fn(timeout) {
    let assert Ok(peer) =
      config
      |> client.with_timeout(duration.milliseconds(timeout))
      |> client.with_headers(fn() {
        process.sleep(3000)
        []
      })
      |> client.connect
    peer
  }
  let reason = fn(peer) {
    let assert Error(error) = client.discover(peer)
    client.reason(error)
  }
  let brief = blocked(200)
  assert reason(brief) == client.TimedOut(client.NotSent)
  client.close(brief)

  let peer = blocked(5000)
  let view =
    client.with_deadline(peer, deadline.after(duration.milliseconds(200)))
  assert reason(view) == client.DeadlinePassed(client.NotSent)

  let _ =
    process.spawn(fn() {
      process.sleep(200)
      client.close(peer)
    })
  assert reason(peer) == client.ClientClosed(client.NotSent)
}
