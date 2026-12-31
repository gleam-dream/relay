//// A client value ends when its view's deadline passes, its token is cancelled,
//// or the client is closed. A program that repeats a call for as long as
//// `is_retryable` allows must stop there, on every transport.

import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/otp/static_supervisor
import gleam/result
import gleam/time/duration
import http_gun
import http_gun/cancellation
import http_gun/config as gun_config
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
    use <- codec.record
    use value <- codec.field("ms", codec.int(), get: fn(value) { value })
    codec.build(value)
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
          client.command("python3", ["test/fixtures/stdio/scripted-peer.py"])
          |> client.stdio
          |> client.connect
        peer
      }),
    ],
    test_with,
  )
}

fn with_http(run: fn(client.Config) -> Nil) -> Nil {
  use endpoint <- with_endpoint
  run(client.http(endpoint))
}

fn with_endpoint(run: fn(client.Endpoint) -> Nil) -> Nil {
  let assert Ok(listener) = http.start(http.new(slow_server()))
  run(endpoint_of(listener))
  http.stop(listener)
}

fn endpoint_of(listener: http.Handler(a)) -> client.Endpoint {
  let assert Ok(endpoint) =
    client.endpoint(
      "http://127.0.0.1:" <> int.to_string(http.port(listener)) <> "/",
    )
  endpoint
}

fn lent(endpoint: client.Endpoint, gun: http_gun.Client) -> client.Config {
  endpoint |> client.with_http_client(client.Lent(gun)) |> client.http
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
  use <- bool.guard(left == 0, [])
  case operation() {
    Ok(_) -> []
    Error(error) -> [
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
    client.command("/bin/sh", ["-c", "read line; exit 0"])
    |> client.stdio
    |> client.connect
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

/// An HTTP Gun client of the application's own.
fn with_gun(settings: gun_config.Config, run: fn(http_gun.Client) -> a) -> a {
  let assert Ok(gun) = http_gun.start(gun_config.allow_loopback(settings))
  let outcome = run(gun)
  http_gun.stop(gun)
  outcome
}

/// Relay cannot read the deadline of a lent client, and HTTP Gun says when it
/// ended the request.
pub fn a_passed_deadline_of_a_lent_client_stops_the_loop_test() {
  use endpoint <- with_endpoint
  use gun <- with_gun(gun_config.default())
  let borrowed = fn(ms) {
    gun
    |> http_gun.with_deadline(deadline.after(duration.milliseconds(ms)))
    |> lent(endpoint, _)
    |> connected
  }
  borrowed(0)
  |> stops_at_once("before", client.DeadlinePassed(client.NotSent))
  let during = [client.DeadlinePassed(client.MaybeSent)]
  let short = borrowed(400)
  assert attempts(fn() { client.call(short, slow(), 1500) }, True) == during
  let short = borrowed(400)
  assert attempts(fn() { follow(short) }, True) == during
}

/// A tool that works in silence is not a lost connection: only the time limits
/// of the call end it, whoever owns the HTTP client.
pub fn silence_does_not_end_a_call_test() {
  use endpoint <- with_endpoint
  use gun <- with_gun(
    gun_config.default()
    |> gun_config.with_idle_timeout(
      gun_config.After(duration.milliseconds(200)),
    ),
  )
  let peer = connected(lent(endpoint, gun))
  assert client.call(peer, slow(), 700) |> result.is_ok
  let brief =
    lent(endpoint, gun)
    |> client.with_timeout(duration.milliseconds(400))
    |> connected
  let assert Error(error) = client.call(brief, slow(), 700)
  assert client.reason(error) == client.TimedOut(client.MaybeSent)
}

/// A stream is quiet for long by nature, so silence is the only sign of a
/// connection that is gone. A new stream can be opened.
pub fn silence_ends_a_listen_stream_test() {
  use endpoint <- with_endpoint
  use gun <- with_gun(
    gun_config.default()
    |> gun_config.with_idle_timeout(
      gun_config.After(duration.milliseconds(200)),
    ),
  )
  let peer = connected(lent(endpoint, gun))
  assert attempts(fn() { follow(peer) }, True)
    == list.repeat(client.TimedOut(client.MaybeSent), most)
}

pub fn listen_timeout_reopens_the_stream_test() {
  use endpoint <- with_endpoint
  let assert Ok(peer) =
    endpoint
    |> client.with_listen_timeout(duration.milliseconds(200))
    |> client.http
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

/// Why a call ended that was interrupted once its handler had begun. `connect`
/// also returns the interruption.
fn interrupted_call(
  connect: fn(client.Endpoint) -> #(client.Client, fn() -> Nil),
) -> client.Error {
  let begun = process.new_subject()
  let handler = fn(ms) {
    process.send(begun, Nil)
    process.sleep(ms)
    Ok("done")
  }
  let assert Ok(listener) =
    http.start(http.new(server.new([tool.handle(slow(), handler)])))
  let #(peer, interrupt) = connect(endpoint_of(listener))
  let ended = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      process.send(ended, client.call(peer, slow(), 1500))
    })
  let assert Ok(Nil) = process.receive(begun, 2000)
  interrupt()
  let assert Ok(Error(error)) = process.receive(ended, 2000)
  http.stop(listener)
  error
}

fn connected(config: client.Config) -> client.Client {
  let assert Ok(peer) = client.connect(config)
  peer
}

pub fn http_request_of_a_closed_client_says_so_test() {
  let error =
    interrupted_call(fn(endpoint) {
      let peer = connected(client.http(endpoint))
      #(peer, fn() { client.close(peer) })
    })
  assert client.reason(error) == client.ClientClosed(client.MaybeSent)

  use config <- with_http
  let peer = connected(config)
  let assert Ok(stream) = listen(peer)
  client.close(peer)
  assert client.reason(end_of(stream)) == client.ClientClosed(client.MaybeSent)
}

fn loopback() -> gun_config.Config {
  gun_config.default() |> gun_config.allow_loopback
}

// The rules of the application's HTTP client refuse loopback, and they do not
// change by themselves.
pub fn loop_through_a_client_that_refuses_the_host_stops_test() {
  use endpoint <- with_endpoint
  let assert Ok(gun) = http_gun.start(gun_config.default())
  let peer = connected(lent(endpoint, gun))
  stops_at_once(peer, "refused host", client.Refused)
  http_gun.stop(gun)
}

// A supervisor starts the HTTP Gun client again, so only the requests on it end.
pub fn restart_of_the_applications_http_client_ends_only_its_requests_test() {
  let name = process.new_name("ended_client_test")
  let assert Ok(supervisor) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(http_gun.supervised(loopback(), name))
    |> static_supervisor.start
  let borrowed = fn(endpoint) {
    connected(lent(endpoint, http_gun.named(name)))
  }
  let restart = fn() {
    let assert Ok(pid) = process.named(name)
    process.kill(pid)
  }
  let lost = client.ConnectionClosed(client.MaybeSent)
  let error = interrupted_call(fn(endpoint) { #(borrowed(endpoint), restart) })
  assert client.reason(error) == lost
  assert client.is_retryable(error, idempotent: True)

  await_restart(name, 200)
  use endpoint <- with_endpoint
  let peer = borrowed(endpoint)
  let assert Ok(stream) = listen(peer)
  restart()
  assert client.reason(end_of(stream)) == lost
  await_restart(name, 200)
  let assert Ok(_) = client.discover(peer)
  let monitor = process.monitor(supervisor.pid)
  process.send_exit(supervisor.pid)
  assert ended_by(monitor) == process.Normal
}

/// Looks every 10 ms, at most `left` times.
fn await_restart(name: process.Name(a), left: Int) -> Nil {
  assert left > 0 as "the supervisor did not start the client again"
  case process.named(name) {
    Ok(_) -> Nil
    Error(Nil) -> {
      process.sleep(10)
      await_restart(name, left - 1)
    }
  }
}

@external(erlang, "relay_race_ffi", "links")
fn links_of(process: process.Pid) -> List(process.Pid)

// The connecting process outlives the connection pool that Relay started, and
// nothing starts that pool again.
pub fn death_of_relays_own_http_client_closes_the_client_test() {
  process.trap_exits(True)
  let error =
    interrupted_call(fn(endpoint) {
      let #(peer, pool, _) = with_pool(client.http(endpoint))
      #(peer, fn() { process.kill(pool) })
    })
  assert client.reason(error) == client.ClientClosed(client.MaybeSent)
  process.trap_exits(False)
}

/// A client, the connection pool that Relay started for it, and the process that
/// stands for the client.
fn with_pool(
  config: client.Config,
) -> #(client.Client, process.Pid, process.Pid) {
  let before = links_of(process.self())
  let peer = connected(config)
  let assert [lifetime] =
    list.filter(links_of(process.self()), fn(pid) {
      !list.contains(before, pid)
    })
  let assert [pool] =
    list.filter(links_of(lifetime), fn(pid) { pid != process.self() })
  #(peer, pool, lifetime)
}

pub fn death_of_relays_own_http_client_ends_the_wait_for_headers_test() {
  process.trap_exits(True)
  let begun = process.new_subject()
  let #(peer, pool, _) = with_pool(client.http(blocking_headers(begun)))
  let ended = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() { process.send(ended, client.discover(peer)) })
  let assert Ok(Nil) = process.receive(begun, 2000)
  process.kill(pool)
  let assert Ok(Error(error)) = process.receive(ended, 2000)
  assert client.reason(error) == client.ClientClosed(client.NotSent)

  stops_at_once(peer, "dead pool", client.ClientClosed(client.NotSent))
  assert process.receive(begun, 100) == Error(Nil)
  process.trap_exits(False)
}

// The application's supervisor may start its client again during the wait.
pub fn stop_of_the_applications_http_client_leaves_the_wait_for_headers_test() {
  let begun = process.new_subject()
  let assert Ok(gun) = http_gun.start(loopback())
  let peer =
    blocking_headers(begun)
    |> lent(gun)
    |> client.with_timeout(duration.milliseconds(300))
    |> connected
  http_gun.stop(gun)
  let assert Error(error) = client.discover(peer)
  assert client.reason(error) == client.TimedOut(client.NotSent)
  assert process.receive(begun, 0) == Ok(Nil)
}

fn blocking_headers(begun: process.Subject(Nil)) -> client.Endpoint {
  let assert Ok(endpoint) = client.endpoint("http://127.0.0.1:9/")
  client.with_headers(endpoint, fn() {
    process.send(begun, Nil)
    process.sleep_forever()
    []
  })
}

pub fn crash_of_relays_own_http_client_reaches_the_connecting_process_test() {
  let assert Ok(endpoint) = client.endpoint("http://127.0.0.1:9/")
  let config = client.http(endpoint)
  let #(#(_, pool, _), connector, _) = connector(fn() { with_pool(config) })
  let monitor = process.monitor(connector)
  process.kill(pool)
  assert ended_by(monitor) == process.Killed
}

fn ended_by(monitor: process.Monitor) -> process.ExitReason {
  let assert Ok(down) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(2000)
  down.reason
}

pub fn read_of_a_closed_subscription_says_cancelled_test() {
  use endpoint <- with_endpoint
  let assert Ok(gun) = http_gun.start(loopback())
  list.each([client.http(endpoint), lent(endpoint, gun)], fn(config) {
    let peer = connected(config)
    let assert Ok(stream) = listen(peer)
    client.close_subscription(stream)
    assert client.reason(end_of(stream)) == client.Cancelled(client.MaybeSent)
    client.close(peer)
  })
  http_gun.stop(gun)
}

/// Connects in another process. Returns what it connected, that process, and
/// how to let it return.
fn connector(connect: fn() -> a) -> #(a, process.Pid, fn() -> Nil) {
  let connections = process.new_subject()
  let connector =
    process.spawn_unlinked(fn() {
      let leave = process.new_subject()
      process.send(connections, #(connect(), leave))
      process.receive_forever(leave)
    })
  let assert Ok(#(connection, leave)) = process.receive(connections, 2000)
  #(connection, connector, fn() { process.send(leave, Nil) })
}

/// A client whose connecting process has ended, by itself or killed. When that
/// `closes` the client, what stands for it has ended too.
fn orphan(transport: Transport, killed: Bool, closes: Bool) -> client.Client {
  let #(#(peer, linked), connector, leave) =
    connector(fn() {
      let before = links_of(process.self())
      let peer = transport.connect()
      let linked =
        links_of(process.self())
        |> list.filter(fn(pid) { !list.contains(before, pid) })
      #(peer, linked)
    })
  let monitor = process.monitor(connector)
  let parts = list.map(linked, process.monitor)
  case killed {
    True -> process.kill(connector)
    False -> leave()
  }
  assert ended_by(monitor)
    == case killed {
      True -> process.Killed
      False -> process.Normal
    }
  case closes {
    True -> {
      assert parts != [] as transport.name
      list.each(parts, ended_by)
    }
    // Nothing happens that a test could wait for.
    False -> process.sleep(200)
  }
  peer
}

pub fn client_whose_connecting_process_was_killed_is_closed_test() {
  use transport <- on_each_transport
  orphan(transport, True, True)
  |> stops_at_once(transport.name, client.ClientClosed(client.NotSent))
}

pub fn client_whose_connecting_process_returned_is_closed_only_over_http_test() {
  use transport <- on_each_transport
  let peer = orphan(transport, False, transport.name == "http")
  case transport.name {
    "http" -> stops_at_once(peer, "http", client.ClientClosed(client.NotSent))
    name -> {
      let assert Ok(_) = listen(peer) as name
      client.close(peer)
    }
  }
}

pub fn return_of_the_connecting_process_ends_the_pool_and_its_requests_test() {
  let monitors = process.new_subject()
  let error =
    interrupted_call(fn(endpoint) {
      let #(#(peer, pool, _), _, leave) =
        connector(fn() { with_pool(client.http(endpoint)) })
      process.send(monitors, process.monitor(pool))
      #(peer, leave)
    })
  assert client.reason(error) == client.ClientClosed(client.MaybeSent)
  let assert Ok(monitor) = process.receive(monitors, 0)
  assert ended_by(monitor) == process.Normal
}

// Two processes close the client while its connecting process returns.
pub fn every_close_returns_once_the_client_has_ended_test() {
  use config <- with_http
  use _ <- list.each(list.repeat(Nil, 20))
  let #(#(peer, pool, lifetime), _, leave) =
    connector(fn() { with_pool(config) })
  let monitor = process.monitor(pool)
  let assert Ok(_) = listen(peer)
  let alive = process.new_subject()
  let close = fn() {
    process.trap_exits(True)
    client.close(peer)
    process.send(alive, process.is_alive(lifetime))
  }
  process.spawn_unlinked(close)
  process.spawn_unlinked(close)
  leave()
  assert process.receive(alive, 2000) == Ok(False)
  assert process.receive(alive, 2000) == Ok(False)
  assert ended_by(monitor) == process.Normal
}

pub fn close_from_the_header_callback_ends_the_call_test() {
  let peers = process.new_subject()
  let assert Ok(endpoint) = client.endpoint("http://127.0.0.1:9/")
  let #(peer, pool, _) =
    endpoint
    |> client.with_headers(fn() {
      let mine = process.new_subject()
      process.send(peers, mine)
      client.close(process.receive_forever(mine))
      []
    })
    |> client.http
    |> with_pool
  let monitor = process.monitor(pool)
  let ended = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() { process.send(ended, client.discover(peer)) })
  let assert Ok(mine) = process.receive(peers, 2000)
  process.send(mine, peer)
  let assert Ok(Error(error)) = process.receive(ended, 2000)
  assert client.reason(error) == client.ClientClosed(client.NotSent)
  assert ended_by(monitor) == process.Normal
}

pub fn ended_client_computes_no_headers_test() {
  use endpoint <- with_endpoint
  let computed = process.new_subject()
  let peer =
    endpoint
    |> client.with_headers(fn() {
      process.send(computed, Nil)
      []
    })
    |> client.http
    |> connected
  client.with_deadline(peer, deadline.after(duration.milliseconds(0)))
  |> stops_at_once("deadline", client.DeadlinePassed(client.NotSent))
  client.close(peer)
  stops_at_once(peer, "closed", client.ClientClosed(client.NotSent))
  assert process.receive(computed, 100) == Error(Nil)
}

// The host takes the connection and never answers the TLS handshake.
pub fn connect_timeout_is_not_the_deadline_of_the_view_test() {
  let #(port, stop) = silent_listener()
  let assert Ok(endpoint) =
    client.endpoint("https://127.0.0.1:" <> int.to_string(port) <> "/")
  let peer =
    endpoint
    |> client.with_http_client(client.Own(duration.milliseconds(100), None))
    |> client.http
    |> connected
  let view = client.with_deadline(peer, deadline.after(duration.seconds(5)))
  let ended = client.TimedOut(client.NotSent)
  let assert Error(error) = client.discover(view)
  assert client.reason(error) == ended
  let assert Error(error) = listen(view)
  assert client.reason(error) == ended
  client.close(peer)
  stop()
}

@external(erlang, "relay_race_ffi", "silent_listener")
fn silent_listener() -> #(Int, fn() -> Nil)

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
  use endpoint <- with_endpoint
  let blocked = fn(timeout) {
    let assert Ok(peer) =
      endpoint
      |> client.with_headers(fn() {
        process.sleep(3000)
        []
      })
      |> client.http
      |> client.with_timeout(duration.milliseconds(timeout))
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

// A view only gets narrower: a library that sets its own deadline or token on a
// client it was given cannot take away the application's.
pub fn a_view_keeps_the_limits_it_already_has_test() {
  use transport <- on_each_transport
  let peer = transport.connect()
  let late = deadline.after(duration.seconds(60))
  let ended = client.DeadlinePassed(client.MaybeSent)
  let soon = deadline.after(duration.milliseconds(300))
  let view = peer |> client.with_deadline(soon) |> client.with_deadline(late)
  let assert Error(error) = client.call(view, slow(), 1500)
  assert client.reason(error) == ended as transport.name
  let soon = deadline.after(duration.milliseconds(300))
  let view = peer |> client.with_deadline(late) |> client.with_deadline(soon)
  let assert Error(error) = client.call(view, slow(), 1500)
  assert client.reason(error) == ended as transport.name

  use first <- cancellation.with_token
  use second <- cancellation.with_token
  let view =
    peer |> client.with_cancellation(first) |> client.with_cancellation(second)
  let assert Ok(stream) = listen(view)
  cancellation.cancel(first)
  assert client.reason(end_of(stream)) == client.Cancelled(client.MaybeSent)
    as transport.name
  let assert Error(error) = client.discover(view)
  assert client.reason(error) == client.Cancelled(client.NotSent)
    as transport.name
  client.close(peer)
}

// The application's limits on the client it lends end the calls of a Relay view
// that has limits of its own.
pub fn a_lent_client_keeps_its_own_limits_test() {
  use endpoint <- with_endpoint
  let assert Ok(gun) = http_gun.start(loopback())
  use applications <- cancellation.with_token
  use views <- cancellation.with_token
  let late = deadline.after(duration.seconds(60))
  let through = fn(gun) {
    connected(lent(endpoint, gun))
    |> client.with_deadline(late)
    |> client.with_cancellation(views)
  }

  let brief =
    gun
    |> http_gun.with_deadline(deadline.after(duration.milliseconds(300)))
    |> through
  let assert Error(error) = client.call(brief, slow(), 1500)
  assert client.reason(error) == client.DeadlinePassed(client.MaybeSent)

  let assert Ok(stream) =
    gun |> http_gun.with_cancellation(applications) |> through |> listen
  cancellation.cancel(applications)
  assert client.reason(end_of(stream)) == client.Cancelled(client.MaybeSent)
  http_gun.stop(gun)
}
