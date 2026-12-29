//// The stdio client when a caller gives up: a late response is dropped, a
//// request that waited too long is never written, and a listener does not
//// hold other callers.

import gleam/erlang/atom
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import http_gun/cancellation
import http_gun/deadline
import json/blueprint/codec.{type Codec}
import relay/client
import relay/content
import relay/internal/transport/stdio_client
import relay/reason_support
import relay/subscriptions
import relay/telemetry
import relay/tool
import sinal

@external(erlang, "relay_ffi", "monotonic_time_ms")
fn monotonic_ms() -> Int

@external(erlang, "relay_ffi", "mailbox_size")
fn mailbox_size(pid: process.Pid) -> Int

// The live heap of the child owner, the one process a connection links.
@external(erlang, "relay_copy_ffi", "linked_heap_bytes")
fn linked_heap_bytes() -> Int

@external(erlang, "erlang", "processes")
fn processes() -> List(process.Pid)

fn milliseconds() -> Codec(Int) {
  use <- codec.record
  use value <- codec.field("ms", codec.int(), get: fn(value) { value })
  codec.build(value)
}

fn scripted(name: String) -> tool.Definition(Int, List(content.ContentBlock)) {
  tool.define_content(name, milliseconds())
}

fn connect() -> client.Client {
  let assert Ok(peer) =
    client.command("python3", ["test/fixtures/stdio/scripted-peer.py"])
    |> client.stdio
    |> client.with_timeout(duration.seconds(5))
    |> client.connect
  peer
}

fn answer(peer: client.Client, name: String) -> String {
  let assert Ok(client.Succeeded(blocks, _)) =
    client.call(peer, scripted(name), 0)
  content.text_of(blocks)
}

// Starts a 1.2 s call in another process and returns once it is in flight.
fn hold_the_child(peer: client.Client) -> process.Subject(Bool) {
  let held = process.new_subject()
  let _ =
    process.spawn(fn() {
      let outcome = client.call(peer, scripted("hold"), 1200)
      process.send(held, case outcome {
        Ok(client.Succeeded(_, _)) -> True
        _ -> False
      })
    })
  process.sleep(200)
  held
}

pub fn requests_after_close_fail_at_once_as_not_sent_test() {
  let assert Ok(peer) =
    client.command("python3", ["test/fixtures/stdio/scripted-peer.py"])
    |> client.stdio
    |> client.with_timeout(duration.seconds(4))
    |> client.connect
  client.close(peer)
  let started = monotonic_ms()
  let assert Error(client.ClientClosed(client.NotSent)) =
    client.call(peer, scripted("count"), 0) |> reason_support.of
  let assert Error(client.ClientClosed(client.NotSent)) =
    client.listen(peer, [subscriptions.ToolsListChanged]) |> reason_support.of
  assert monotonic_ms() - started < 2000
}

pub fn late_response_after_cancellation_is_dropped_test() {
  let peer = connect()
  let outcome = {
    use token <- cancellation.with_token
    let _ =
      process.spawn(fn() {
        process.sleep(200)
        cancellation.cancel(token)
      })
    peer
    |> client.with_cancellation(token)
    |> client.call(scripted("late"), 0)
  }
  let assert Error(client.Cancelled(_)) = outcome |> reason_support.of
  // The peer answered the cancelled request after the cancellation. The
  // next call still gets its own answer from the same child.
  assert answer(peer, "cancels") == "1"
  assert answer(peer, "count") == "0"
  client.close(peer)
}

pub fn request_that_timed_out_while_waiting_is_never_written_test() {
  let peer = connect()
  let held = hold_the_child(peer)
  let assert Error(client.DeadlinePassed(_)) =
    peer
    |> client.with_deadline(deadline.after(duration.milliseconds(300)))
    |> client.call(scripted("mutate"), 0)
    |> reason_support.of
  let assert Ok(True) = process.receive(held, 5000)
  assert answer(peer, "count") == "0"
  client.close(peer)
}

pub fn request_cancelled_while_waiting_is_never_written_test() {
  let peer = connect()
  let held = hold_the_child(peer)
  let outcome = {
    use token <- cancellation.with_token
    let _ =
      process.spawn(fn() {
        process.sleep(200)
        cancellation.cancel(token)
      })
    peer
    |> client.with_cancellation(token)
    |> client.call(scripted("mutate"), 0)
  }
  let assert Error(client.Cancelled(_)) = outcome |> reason_support.of
  let assert Ok(True) = process.receive(held, 5000)
  assert answer(peer, "count") == "0"
  client.close(peer)
}

pub fn request_whose_caller_exited_while_waiting_is_never_written_test() {
  let peer = connect()
  let held = hold_the_child(peer)
  let caller =
    process.spawn_unlinked(fn() { client.call(peer, scripted("mutate"), 0) })
  process.sleep(200)
  process.kill(caller)
  let assert Ok(True) = process.receive(held, 5000)
  assert answer(peer, "count") == "0"
  client.close(peer)
}

pub fn caller_exit_cancels_its_request_in_flight_test() {
  let peer = connect()
  let caller =
    process.spawn_unlinked(fn() { client.call(peer, scripted("late"), 0) })
  process.sleep(200)
  process.kill(caller)
  // The child is told at once and stays usable; without the cancellation
  // the abandoned request would hold the child until its timeout.
  let started = monotonic_ms()
  assert answer(peer, "cancels") == "1"
  assert monotonic_ms() - started < 2000
  client.close(peer)
}

pub fn waiting_for_a_notification_does_not_hold_other_callers_test() {
  let peer = connect()
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let called = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.sleep(200)
      let started = monotonic_ms()
      let first = answer(peer, "mutate")
      let second = answer(peer, "count")
      process.send(called, #(first, second, monotonic_ms() - started))
    })
  let assert Ok(None) =
    client.next_notification(subscription, duration.milliseconds(1500))
  let assert Ok(#("mutated", "1", elapsed)) = process.receive(called, 5000)
  assert elapsed < 1000
  client.close_subscription(subscription)
  client.close(peer)
}

pub fn request_that_times_out_during_a_notification_wait_is_cancelled_test() {
  let peer = connect()
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let called = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.sleep(100)
      let outcome =
        peer
        |> client.with_deadline(deadline.after(duration.milliseconds(300)))
        |> client.call(scripted("late"), 0)
        |> reason_support.of
      process.send(called, outcome)
    })
  let started = monotonic_ms()
  let assert Ok(None) =
    client.next_notification(subscription, duration.milliseconds(1500))
  // The request's timeout is not the end of the notification wait.
  assert monotonic_ms() - started >= 1400
  let assert Ok(Error(client.DeadlinePassed(_))) = process.receive(called, 1000)
  // The child was told, its late answer was dropped, and it stays usable.
  assert answer(peer, "cancels") == "1"
  client.close_subscription(subscription)
  client.close(peer)
}

pub fn listen_ends_when_its_view_is_cancelled_test() {
  let peer = connect()
  use token <- cancellation.with_token
  let assert Ok(subscription) =
    client.with_cancellation(peer, token)
    |> client.listen([subscriptions.ToolsListChanged])
  let _ =
    process.spawn(fn() {
      process.sleep(200)
      cancellation.cancel(token)
    })
  let started = monotonic_ms()
  let assert Error(client.Cancelled(client.MaybeSent)) =
    client.next_notification(subscription, duration.seconds(3))
    |> reason_support.of
  assert monotonic_ms() - started < 1500
  // The child was told at once and serves other calls.
  assert answer(peer, "cancels") == "1"
  assert monotonic_ms() - started < 1500
  client.close(peer)
}

pub fn listen_ends_at_its_view_deadline_test() {
  let peer = connect()
  // The child is up once it answers, so its start costs the view no time.
  assert answer(peer, "cancels") == "0"
  let assert Ok(subscription) =
    client.with_deadline(peer, deadline.after(duration.milliseconds(1000)))
    |> client.listen([subscriptions.ToolsListChanged])
  let started = monotonic_ms()
  let assert Error(client.DeadlinePassed(client.MaybeSent)) =
    client.next_notification(subscription, duration.seconds(3))
    |> reason_support.of
  assert monotonic_ms() - started < 1500
  assert answer(peer, "cancels") == "1"
  client.close(peer)
}

pub fn listen_cancelled_before_its_acknowledgement_ends_test() {
  let assert Ok(peer) =
    client.command("/bin/sh", ["-c", "while IFS= read -r line; do :; done"])
    |> client.stdio
    |> client.with_timeout(duration.seconds(3))
    |> client.connect
  use token <- cancellation.with_token
  let _ =
    process.spawn(fn() {
      process.sleep(200)
      cancellation.cancel(token)
    })
  let started = monotonic_ms()
  let assert Error(client.Cancelled(client.MaybeSent)) =
    client.with_cancellation(peer, token)
    |> client.listen([subscriptions.ToolsListChanged])
    |> reason_support.of
  assert monotonic_ms() - started < 1500
  client.close(peer)
}

pub fn late_notifications_for_a_closed_subscription_are_dropped_test() {
  let assert Ok(peer) =
    client.command("python3", ["test/fixtures/stdio/late-notifications-peer.py"])
    |> client.stdio
    |> client.with_timeout(duration.seconds(5))
    |> client.connect
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  // The peer sends 300 more notifications for it, more than the client
  // buffers, before it answers the next call.
  client.close_subscription(subscription)
  assert answer(peer, "first") == "answered"
  assert answer(peer, "second") == "answered"
  client.close(peer)
}

pub fn closed_streams_leave_nothing_behind_test() {
  let before = linked_heap_bytes()
  let peer = connect()
  let open_and_close = fn(times) {
    list.repeat(Nil, times)
    |> list.each(fn(_) {
      let assert Ok(subscription) =
        client.listen(peer, [subscriptions.ToolsListChanged])
      client.close_subscription(subscription)
    })
    // The child has read every cancellation once it answers.
    let _ = answer(peer, "cancels")
    linked_heap_bytes() - before
  }
  let few = open_and_close(300)
  let many = open_and_close(3000)
  assert many - few < 32_768
  client.close(peer)
}

pub fn stream_of_an_exited_child_is_closed_test() {
  let peer = connect()
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let assert Error(client.ClientClosed(client.MaybeSent)) =
    client.call(peer, scripted("exit"), 0) |> reason_support.of
  assert next_reason(subscription) == client.ClientClosed(client.Completed)
  client.close(peer)
}

// The server received and acknowledged the listen, however its stream ended.
pub fn stream_that_ended_was_completed_test() {
  let peer = connect()
  let open = fn() {
    let assert Ok(subscription) =
      client.listen(peer, [subscriptions.ToolsListChanged])
    subscription
  }
  let closed = open()
  client.close_subscription(closed)
  assert next_reason(closed) == client.ConnectionClosed(client.Completed)

  // The child exits during the wait.
  let waiting = open()
  let _ =
    process.spawn(fn() {
      process.sleep(200)
      client.call(peer, scripted("exit"), 0)
    })
  let assert Error(client.ClientClosed(client.Completed)) =
    client.next_notification(waiting, duration.seconds(4)) |> reason_support.of
  client.close(peer)

  let peer = connect()
  let assert Ok(left_open) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  client.close(peer)
  assert next_reason(left_open) == client.ClientClosed(client.Completed)
}

fn next_reason(subscription: client.Subscription) -> client.Reason {
  let assert Error(reason) =
    client.next_notification(subscription, duration.milliseconds(200))
    |> reason_support.of
  reason
}

pub fn stream_whose_caller_exits_is_cancelled_test() {
  let peer = connect()
  let assert Ok(kept) = client.listen(peer, [subscriptions.ToolsListChanged])
  let opened = process.new_subject()
  process.spawn_unlinked(fn() {
    let outcome = client.listen(peer, [subscriptions.ToolsListChanged])
    process.send(opened, result.is_ok(outcome))
  })
  let assert Ok(True) = process.receive(opened, 4000)
  assert eventually_cancelled(peer, 100) == "1"
  // Only the stream of the exited caller ended.
  let assert Ok(None) =
    client.next_notification(kept, duration.milliseconds(100))
  client.close(peer)
}

pub fn listen_whose_caller_exits_before_its_acknowledgement_is_cancelled_test() {
  let assert Ok(peer) =
    client.command("python3", ["test/fixtures/stdio/scripted-peer.py", "silent"])
    |> client.stdio
    |> client.connect
  let listener =
    process.spawn_unlinked(fn() {
      client.listen(peer, [subscriptions.ToolsListChanged])
    })
  process.sleep(200)
  process.kill(listener)
  assert eventually_cancelled(peer, 100) == "1"
  client.close(peer)
}

// How many cancellations the child read, once there is one.
fn eventually_cancelled(peer: client.Client, tries: Int) -> String {
  case answer(peer, "cancels") {
    "0" if tries > 0 -> {
      process.sleep(20)
      eventually_cancelled(peer, tries - 1)
    }
    found -> found
  }
}

fn cancel_a_call(peer: client.Client, name: String, after: Int) -> Nil {
  use token <- cancellation.with_token
  let _ =
    process.spawn(fn() {
      process.sleep(after)
      cancellation.cancel(token)
    })
  let assert Error(client.Cancelled(_)) =
    client.with_cancellation(peer, token)
    |> client.call(scripted(name), 0)
    |> reason_support.of
  Nil
}

pub fn closed_streams_do_not_displace_a_cancelled_call_test() {
  let assert Ok(peer) =
    client.command("python3", ["test/fixtures/stdio/scripted-peer.py", "quiet"])
    |> client.stdio
    |> client.connect
  cancel_a_call(peer, "keep", 200)
  list.repeat(Nil, 257)
  |> list.each(fn(_) {
    let assert Ok(subscription) =
      client.listen(peer, [subscriptions.ToolsListChanged])
    client.close_subscription(subscription)
    client.close_subscription(subscription)
  })
  assert answer(peer, "flush") == "flushed"
  assert answer(peer, "count") == "0"
  client.close(peer)
}

// 257 cancellations take several seconds; gleeunit stops a plain test after 5.
pub fn answered_calls_do_not_displace_a_cancelled_call_test_() {
  #(atom.create("timeout"), 60, fn() {
    let peer = connect()
    cancel_a_call(peer, "keep", 200)
    list.repeat(Nil, 257) |> list.each(fn(_) { cancel_a_call(peer, "late", 5) })
    assert answer(peer, "flush") == "flushed"
    assert answer(peer, "count") == "0"
    client.close(peer)
  })
}

pub fn listen_cancelled_while_waiting_is_never_written_test() {
  let peer = connect()
  let held = hold_the_child(peer)
  use token <- cancellation.with_token
  let _ =
    process.spawn(fn() {
      process.sleep(200)
      cancellation.cancel(token)
    })
  let assert Error(client.Cancelled(_)) =
    client.with_cancellation(peer, token)
    |> client.listen([subscriptions.ToolsListChanged])
    |> reason_support.of
  let assert Ok(True) = process.receive(held, 5000)
  // Neither the request nor a cancellation of it reached the child.
  assert answer(peer, "cancels") == "0"
  client.close(peer)
}

pub fn closing_a_subscription_does_not_wait_for_a_call_in_flight_test() {
  let assert Ok(peer) =
    client.command("python3", ["test/fixtures/stdio/late-notifications-peer.py"])
    |> client.stdio
    |> client.with_timeout(duration.seconds(2))
    |> client.connect
  let assert Ok(subscription) =
    client.listen(peer, [subscriptions.ToolsListChanged])
  let called = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(called, client.call(peer, scripted("after-cancellation"), 0))
    })
  process.sleep(200)
  // The peer answers the call once it read the cancellation, after sending
  // more late notifications than the client buffers.
  client.close_subscription(subscription)
  let assert Ok(Ok(client.Succeeded(_, _))) = process.receive(called, 4000)
  assert answer(peer, "next") == "answered"
  client.close(peer)
}

pub fn cancelled_queued_requests_are_never_written_however_many_test() {
  let assert Ok(peer) =
    client.command("python3", ["test/fixtures/stdio/scripted-peer.py"])
    |> client.with_max_pending_calls(400)
    |> client.stdio
    |> client.with_timeout(duration.seconds(5))
    |> client.connect
  let held = hold_the_child(peer)
  // More queued requests are cancelled than the 256 given-up ids the child
  // owner remembers for late responses.
  let done = process.new_subject()
  list.repeat(Nil, 300)
  |> list.each(fn(_) {
    process.spawn(fn() {
      let outcome = {
        use token <- cancellation.with_token
        let _ =
          process.spawn(fn() {
            process.sleep(300)
            cancellation.cancel(token)
          })
        peer
        |> client.with_cancellation(token)
        |> client.call(scripted("mutate"), 0)
      }
      process.send(done, outcome |> reason_support.of)
    })
  })
  list.repeat(Nil, 300)
  |> list.each(fn(_) {
    let assert Ok(Error(client.Cancelled(_))) = process.receive(done, 5000)
  })
  let assert Ok(True) = process.receive(held, 5000)
  assert answer(peer, "count") == "0"
  client.close(peer)
}

// --- one owner for calls and streams -----------------------------------------

fn connect_with(argument: String) -> client.Client {
  let assert Ok(peer) =
    client.command("python3", ["test/fixtures/stdio/scripted-peer.py", argument])
    |> client.stdio
    |> client.connect
  peer
}

fn listen(peer: client.Client) -> client.Subscription {
  let assert Ok(subscription) =
    client.listen(peer, [
      subscriptions.ToolsListChanged,
      subscriptions.PromptsListChanged,
    ])
  subscription
}

fn ask(peer: client.Client, name: String, argument: Int) -> String {
  let assert Ok(client.Succeeded(blocks, _)) =
    client.call(peer, scripted(name), argument)
  content.text_of(blocks)
}

// Reads what is buffered: how many notifications, and what came after them.
fn drain(
  subscription: client.Subscription,
  read: Int,
) -> #(Int, Result(Nil, client.Reason)) {
  case client.next_notification(subscription, duration.milliseconds(100)) {
    Ok(Some(_)) -> drain(subscription, read + 1)
    Ok(None) -> #(read, Ok(Nil))
    Error(error) -> #(read, Error(client.reason(error)))
  }
}

pub fn stream_keeps_256_unread_notifications_test() {
  let peer = connect()
  let first = listen(peer)
  let last = listen(peer)
  assert ask(peer, "flood", 256) == "flooded"
  assert drain(first, 0) == #(256, Ok(Nil))
  assert drain(last, 0) == #(1, Ok(Nil))
  client.close(peer)
}

pub fn stream_past_its_bound_ends_alone_test() {
  let peer = connect()
  let first = listen(peer)
  let last = listen(peer)
  assert ask(peer, "flood", 600) == "flooded"
  let assert #(256, Error(client.MalformedResponse(detail))) = drain(first, 0)
  assert string.contains(detail, "256")
  assert next_reason(first) == client.ConnectionClosed(client.Completed)
  // The other stream and the calls go on, and the child was told once.
  assert drain(last, 0) == #(1, Ok(Nil))
  assert answer(peer, "cancels") == "1"
  client.close(peer)
}

pub fn unread_notifications_survive_the_child_test() {
  let peer = connect()
  let stream = listen(peer)
  let assert Error(client.ClientClosed(client.MaybeSent)) =
    client.call(peer, scripted("flood-exit"), 3) |> reason_support.of
  assert drain(stream, 0) == #(3, Error(client.ClientClosed(client.Completed)))
  client.close(peer)
}

pub fn frames_that_name_no_exchange_are_dropped_test() {
  let assert Ok(peer) =
    client.command("python3", [
      "-c",
      "import json, sys\nfor line in sys.stdin:\n    r = json.loads(line)\n    for _ in range(300):\n        print(json.dumps({'jsonrpc': '2.0', 'method': 'notifications/tools/list_changed'}), flush=True)\n    for i in ['stray', r['id']]:\n        print(json.dumps({'jsonrpc': '2.0', 'id': i, 'result': {'resultType': 'complete', 'content': [{'type': 'text', 'text': i}]}}), flush=True)\n",
    ])
    |> client.stdio
    |> client.connect
  assert answer(peer, "first") != "stray"
  assert answer(peer, "second") != "stray"
  client.close(peer)
}

pub fn timed_out_call_ends_only_itself_test() {
  let peer = connect()
  assert answer(peer, "count") == "0"
  let assert Error(client.DeadlinePassed(client.MaybeSent)) =
    client.with_deadline(peer, deadline.after(duration.milliseconds(300)))
    |> client.call(scripted("late"), 0)
    |> reason_support.of
  assert answer(peer, "cancels") == "1"
  client.close(peer)
}

pub fn timed_out_listen_ends_only_itself_test() {
  let peer = connect_with("silent")
  let assert Error(client.DeadlinePassed(client.MaybeSent)) =
    client.with_deadline(peer, deadline.after(duration.milliseconds(300)))
    |> client.listen([subscriptions.ToolsListChanged])
    |> reason_support.of
  assert answer(peer, "cancels") == "1"
  client.close(peer)
}

pub fn notification_after_a_wait_ran_out_is_kept_test() {
  let peer = connect()
  let stream = listen(peer)
  let held = process.new_subject()
  let _ =
    process.spawn(fn() { process.send(held, ask(peer, "hold-notify", 1500)) })
  process.sleep(100)
  let started = monotonic_ms()
  let assert Ok(None) =
    client.next_notification(stream, duration.milliseconds(100))
  // A call in flight does not delay the end of the wait.
  assert monotonic_ms() - started < 1000
  let assert Ok("held") = process.receive(held, 4000)
  assert drain(stream, 0) == #(1, Ok(Nil))
  client.close(peer)
}

pub fn refused_listen_reports_the_servers_error_test() {
  let peer = connect_with("refuse")
  let assert Error(client.RpcError(-32_601, "no streams here", _)) =
    client.listen(peer, [subscriptions.ToolsListChanged]) |> reason_support.of
  assert answer(peer, "count") == "0"
  client.close(peer)
}

// Nothing is sent to a child whose output cannot be trusted, and the calls say
// so. The reason is an event, because no call was there to receive it.
pub fn invalid_output_before_the_first_call_sends_nothing_test() {
  let rejected = process.new_subject()
  let attachment =
    sinal.observe(telemetry.client_output_rejected_event(), fn(_, meta) {
      case meta.client == Some("idle-output") {
        True -> process.send(rejected, meta.detail)
        False -> Nil
      }
    })
  let assert Ok(peer) =
    client.command("/bin/sh", [
      "-c",
      "printf 'starting\\nnow\\n'; cat >/dev/null",
    ])
    |> client.stdio
    |> client.with_label("idle-output")
    |> client.connect
  let assert Ok(detail) = process.receive(rejected, 2000)
  assert string.contains(detail, "JSON")
  let assert Error(client.ClientClosed(client.NotSent)) =
    client.discover(peer) |> reason_support.of
  let assert Error(client.ClientClosed(client.NotSent)) =
    client.discover(peer) |> reason_support.of
  // The second bad line follows a connection that is already closed.
  let assert Error(Nil) = process.receive(rejected, 100)
  let assert Ok(Nil) = sinal.detach(attachment)
  client.close(peer)
}

// Only the call that was sent may have had an effect.
pub fn invalid_output_ends_a_waiting_call_as_not_sent_test() {
  let assert Ok(peer) =
    client.command("/bin/sh", ["-c", "read line; sleep 1; echo oops; cat"])
    |> client.stdio
    |> client.connect
  let reasons = process.new_subject()
  let ask = fn() {
    process.spawn(fn() {
      client.discover(peer) |> reason_support.of |> process.send(reasons, _)
    })
  }
  let _ = ask()
  process.sleep(300)
  let _ = ask()
  let ended =
    list.repeat(Nil, 2)
    |> list.map(fn(_) {
      let assert Ok(Error(reason)) = process.receive(reasons, 4000)
      reason
    })
  assert list.contains(ended, client.ClientClosed(client.NotSent))
  assert list.any(ended, fn(reason) {
    case reason {
      client.MalformedResponse(_) -> True
      _ -> False
    }
  })
  client.close(peer)
}

// Observers are application code, and run apart from the owner.
pub fn slow_observer_of_rejected_output_holds_nobody_test() {
  let entered = process.new_subject()
  let attachment =
    sinal.observe(telemetry.client_output_rejected_event(), fn(_, meta) {
      case meta.client == Some("slow-observer") {
        True -> {
          process.send(entered, Nil)
          process.sleep(1500)
        }
        False -> Nil
      }
    })
  let assert Ok(peer) =
    client.command("/bin/sh", ["-c", "echo starting; cat >/dev/null"])
    |> client.stdio
    |> client.with_label("slow-observer")
    |> client.connect
  let assert Ok(Nil) = process.receive(entered, 2000)
  let started = monotonic_ms()
  let assert Error(client.ClientClosed(client.NotSent)) =
    client.discover(peer) |> reason_support.of
  client.close(peer)
  assert monotonic_ms() - started < 1000
  let assert Ok(Nil) = sinal.detach(attachment)
}

pub fn stream_closed_during_a_read_reports_its_end_test() {
  let peer = connect()
  let stream = listen(peer)
  let _ =
    process.spawn(fn() {
      process.sleep(200)
      client.close_subscription(stream)
    })
  let assert Error(client.ConnectionClosed(client.Completed)) =
    client.next_notification(stream, duration.seconds(3)) |> reason_support.of
  assert answer(peer, "cancels") == "1"
  client.close(peer)
}

pub fn client_closed_during_a_read_reports_the_end_of_the_stream_test() {
  let peer = connect()
  let assert Ok(stream) = client.listen(peer, [subscriptions.ToolsListChanged])
  let _ =
    process.spawn(fn() {
      process.sleep(200)
      client.close(peer)
    })
  let assert Error(client.ClientClosed(client.Completed)) =
    client.next_notification(stream, duration.seconds(3)) |> reason_support.of
}

// Closing an old stream again must not make the client forget a call that was
// cancelled and not answered: its late answer would then close the child.
pub fn streams_closed_again_do_not_displace_a_cancelled_call_test() {
  let assert Ok(peer) =
    client.command("python3", ["test/fixtures/stdio/scripted-peer.py", "quiet"])
    |> client.stdio
    |> client.connect
  let streams =
    list.repeat(Nil, 512)
    |> list.map(fn(_) {
      let assert Ok(stream) =
        client.listen(peer, [subscriptions.ToolsListChanged])
      client.close_subscription(stream)
      stream
    })
  cancel_a_call(peer, "keep", 200)
  list.each(streams, client.close_subscription)
  assert answer(peer, "flush") == "flushed"
  assert answer(peer, "count") == "0"
  client.close(peer)
}

// Gives the child a call during which it reads nothing, and one that is larger
// than the pipe. Both time out, and the child is told of both.
fn fill_the_pipe(peer: client.Client, deaf_for: Int) -> Nil {
  let brief = fn() {
    client.with_deadline(peer, deadline.after(duration.milliseconds(200)))
  }
  let assert Error(client.DeadlinePassed(client.MaybeSent)) =
    client.call(brief(), scripted("deaf"), deaf_for) |> reason_support.of
  let assert Error(client.DeadlinePassed(client.MaybeSent)) =
    client.call(brief(), large(), string.repeat("x", 300_000))
    |> reason_support.of
  Nil
}

fn large() -> tool.Definition(String, List(content.ContentBlock)) {
  tool.define_content("mutate", {
    use <- codec.record
    use text <- codec.field("text", codec.string(), get: fn(text) { text })
    codec.build(text)
  })
}

pub fn full_pipe_does_not_hold_what_the_child_sends_test() {
  let peer = connect()
  let stream = listen(peer)
  fill_the_pipe(peer, 3000)
  let assert Ok(Some(_)) =
    client.next_notification(stream, duration.milliseconds(1500))
  client.close(peer)
}

pub fn request_behind_a_full_pipe_is_not_sent_test() {
  let peer = connect()
  fill_the_pipe(peer, 1500)
  let assert Error(client.DeadlinePassed(client.NotSent)) =
    client.with_deadline(peer, deadline.after(duration.milliseconds(200)))
    |> client.call(large(), string.repeat("x", 300_000))
    |> reason_support.of
  // The child reads again, and only the first large call reached it.
  assert answer(peer, "count") == "1"
  client.close(peer)
}

/// The write that a child never took ends with its connection, so it holds no
/// later call.
pub fn connection_lost_with_a_full_pipe_fails_later_calls_at_once_test() {
  list.each(
    ["sleep 1", "sleep 1; echo garbage; exec cat >/dev/null"],
    fn(script) {
      let assert Ok(peer) =
        client.command("/bin/sh", ["-c", script])
        |> client.stdio
        |> client.connect
      let call = fn(size) {
        client.with_deadline(peer, deadline.after(duration.seconds(3)))
        |> client.call(large(), string.repeat("x", size))
        |> reason_support.of
      }
      let assert Error(lost) = call(600_000)
      assert case lost {
        client.ClientClosed(client.MaybeSent) | client.MalformedResponse(..) ->
          True
        _ -> False
      }
        as string.inspect(lost)
      assert call(1) == Error(client.ClientClosed(client.NotSent))
      client.close(peer)
    },
  )
}

pub fn close_leaves_no_process_behind_a_full_pipe_test() {
  let before = list.length(processes())
  let peer = connect()
  fill_the_pipe(peer, 3000)
  client.close(peer)
  process.sleep(300)
  assert list.length(processes()) <= before
}

pub fn unread_stream_ends_at_its_deadline_test() {
  let peer = connect()
  let assert Ok(stream) =
    client.with_deadline(peer, deadline.after(duration.milliseconds(300)))
    |> client.listen([subscriptions.ToolsListChanged])
  process.sleep(500)
  // The child is told although nobody reads.
  assert answer(peer, "cancels") == "1"
  let assert Error(client.DeadlinePassed(client.MaybeSent)) =
    client.next_notification(stream, duration.milliseconds(100))
    |> reason_support.of
  client.close(peer)
}

pub fn waiting_listens_are_bounded_test() {
  let assert Ok(peer) =
    client.command("python3", ["test/fixtures/stdio/scripted-peer.py"])
    |> client.with_max_pending_calls(1)
    |> client.stdio
    |> client.connect
  let held = hold_the_child(peer)
  let results = process.new_subject()
  list.repeat(Nil, 4)
  |> list.each(fn(_) {
    process.spawn(fn() {
      client.listen(peer, [subscriptions.ToolsListChanged])
      |> result.map(fn(_) { Nil })
      |> result.map_error(client.reason)
      |> process.send(results, _)
    })
  })
  let ended =
    list.repeat(Nil, 4)
    |> list.map(fn(_) {
      let assert Ok(ended) = process.receive(results, 4000)
      ended
    })
  assert list.count(ended, fn(outcome) { outcome == Ok(Nil) }) == 1
  assert list.count(ended, fn(outcome) {
      outcome == Error(client.TooManyPendingCalls(1))
    })
    == 3
  let assert Ok(True) = process.receive(held, 4000)
  client.close(peer)
}

pub fn connecting_ends_at_its_timeout_test() {
  let before = mailbox_size(process.self())
  let started = monotonic_ms()
  let assert Error(Nil) =
    stdio_client.connect(
      fn() {
        process.sleep(1500)
        stdio_client.Command("/bin/cat", [], [], 10)
      },
      timeout_ms: 100,
      max_frame_bytes: 1000,
      max_pending: 1,
      rejected: fn(_) { Nil },
    )
  assert monotonic_ms() - started < 1000
  process.sleep(1600)
  assert mailbox_size(process.self()) == before
}

// One call in flight, one waiting, and the others refused, also when they all
// arrive at once.
pub fn pending_limit_counts_calls_test() {
  let assert Ok(peer) =
    client.command("python3", ["test/fixtures/stdio/scripted-peer.py"])
    |> client.with_max_pending_calls(1)
    |> client.stdio
    |> client.connect
  let results = process.new_subject()
  list.repeat(Nil, 6)
  |> list.each(fn(_) {
    process.spawn(fn() {
      client.call(peer, scripted("hold"), 200)
      |> result.is_ok
      |> process.send(results, _)
    })
  })
  let done =
    list.repeat(Nil, 6)
    |> list.map(fn(_) {
      let assert Ok(done) = process.receive(results, 4000)
      done
    })
  assert list.count(done, fn(ok) { ok }) == 2
  client.close(peer)
}

pub fn waiting_call_goes_on_when_the_one_before_it_times_out_test() {
  let peer = connect()
  let ended = process.new_subject()
  let _ =
    process.spawn(fn() {
      client.with_deadline(peer, deadline.after(duration.milliseconds(500)))
      |> client.call(scripted("keep"), 0)
      |> reason_support.of
      |> process.send(ended, _)
    })
  process.sleep(100)
  assert answer(peer, "cancels") == "1"
  let assert Ok(Error(client.DeadlinePassed(client.MaybeSent))) =
    process.receive(ended, 1000)
  client.close(peer)
}

pub fn work_that_already_ended_is_never_written_test() {
  let peer = connect()
  let expired =
    client.with_deadline(peer, deadline.after(duration.milliseconds(0)))
  let assert Error(client.DeadlinePassed(client.NotSent)) =
    client.call(expired, scripted("mutate"), 0) |> reason_support.of
  use token <- cancellation.with_token
  cancellation.cancel(token)
  let cancelled = client.with_cancellation(peer, token)
  let assert Error(client.Cancelled(client.NotSent)) =
    client.call(cancelled, scripted("mutate"), 0) |> reason_support.of
  let assert Error(client.Cancelled(client.NotSent)) =
    client.listen(cancelled, [subscriptions.ToolsListChanged])
    |> reason_support.of
  assert answer(peer, "count") == "0"
  assert answer(peer, "cancels") == "0"
  client.close(peer)
}
