//// What is left of a stdio child once its client is gone, seen by the
//// operating system. Every test asks for the whole process group: the child,
//// what the child started, and any helper of Relay.

import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import relay/client

@external(erlang, "relay_child_life_ffi", "groups")
fn groups() -> List(Int)

/// Whether the program with this process id runs.
@external(erlang, "relay_child_life_ffi", "runs")
fn runs(id: Int) -> Bool

@external(erlang, "relay_child_life_ffi", "alive")
fn alive(group: Int) -> Bool

/// Whether the full pipe of this child holds up the process that writes to it.
@external(erlang, "relay_child_life_ffi", "writer_waits")
fn writer_waits(group: Int) -> Bool

@external(erlang, "relay_child_life_ffi", "exits_within")
fn exits_within(vm: Port, ms: Int) -> Bool

@external(erlang, "erlang", "halt")
fn halt() -> Nil

@external(erlang, "relay_child_life_ffi", "start_vm")
fn start_vm(function: String) -> Port

@external(erlang, "relay_child_life_ffi", "start_vm_ignoring_hup")
fn start_vm_ignoring_hup(function: String) -> Port

@external(erlang, "relay_child_life_ffi", "vm_groups")
fn vm_groups(vm: Port) -> List(Int)

@external(erlang, "relay_child_life_ffi", "kill_vm")
fn kill_vm(vm: Port) -> Nil

@external(erlang, "relay_child_life_ffi", "tell_groups")
fn tell_groups() -> Nil

@external(erlang, "relay_child_life_ffi", "take_all_ports")
fn take_all_ports(ms: Int) -> Nil

@external(erlang, "relay_ffi", "monotonic_time_ms")
fn monotonic_ms() -> Int

@external(erlang, "relay_ffi", "read_file")
fn read_file(path: String) -> Result(String, String)

/// Never looks at its input.
const hangs = "exec sleep 60"

/// Obeys a request to stop, but the program it started does not.
const grandchild = "sh -c 'trap \"\" TERM; exec sleep 60' & exec sleep 60"

/// Leaves a program behind that ignores a request to stop and holds the output.
const leaves = "sh -c 'trap \"\" TERM; exec sleep 60' & sleep 1"

fn shell(script: String) -> client.Command {
  client.command("/bin/sh", ["-c", script])
}

fn start(command: client.Command) -> #(client.Client, Int) {
  let before = groups()
  let assert Ok(peer) = client.connect(client.stdio(command))
  let assert [group] =
    list.filter(groups(), fn(id) { !list.contains(before, id) })
  #(peer, group)
}

/// Sends a request of this size to a child that reads nothing.
fn ask(peer: client.Client, bytes: Int) -> Nil {
  let big = [#("big", json.string(string.repeat("x", bytes)))]
  process.spawn_unlinked(fn() { client.call_raw(peer, "tools/list", None, big) })
  Nil
}

/// Starts this child and sends it a request that no pipe can hold. When this
/// returns, the write waits for the child.
fn start_stuck(command: client.Command) -> #(client.Client, Int) {
  let #(peer, group) = start(command)
  ask(peer, 1_000_000)
  assert wait_until(50, fn() { writer_waits(group) })
  #(peer, group)
}

fn close(peer: client.Client) -> Nil {
  let started = monotonic_ms()
  client.close(peer)
  assert monotonic_ms() - started < 1000
}

fn seconds(count: Int, test_: fn() -> Nil) -> #(Atom, Int, fn() -> Nil) {
  #(atom.create("timeout"), count, test_)
}

fn wait_until_gone(group: Int, tries: Int) -> Bool {
  wait_until(tries, fn() { !alive(group) })
}

/// Looks five times a second.
fn wait_until(tries: Int, holds: fn() -> Bool) -> Bool {
  case holds(), tries {
    True, _ -> True
    False, 0 -> False
    False, _ -> {
      process.sleep(200)
      wait_until(tries - 1, holds)
    }
  }
}

/// All with the default limits, side by side, because each takes its time.
pub fn nothing_outlives_its_client_test_() -> #(Atom, Int, fn() -> Nil) {
  use <- seconds(90)
  let #(hanging, hanging_group) = start(shell(hangs))
  let #(parent, parent_group) = start(shell(grandchild))
  let #(stuck, stuck_group) = start_stuck(shell(grandchild))
  let vm = start_vm("hold_children")
  let closed = [hanging_group, parent_group, stuck_group]
  let orphans = vm_groups(vm)
  assert list.length(orphans) == 2
  let all = list.append(closed, orphans)
  process.sleep(1000)
  assert list.all(all, alive)

  close(hanging)
  close(parent)
  close(stuck)
  kill_vm(vm)
  // A child has ten seconds to finish.
  process.sleep(8000)
  assert list.all(all, alive)
  process.sleep(7000)
  assert list.filter(all, alive) == []
}

/// Runs in a VM of its own, which is killed.
pub fn hold_children() -> Nil {
  let _ = start(shell(grandchild))
  let _ = start_stuck(shell(grandchild))
  tell_groups()
  process.sleep_forever()
}

/// The child ends however much of a request the pipe has taken.
pub fn a_request_of_any_size_does_not_keep_the_child_test_() -> #(
  Atom,
  Int,
  fn() -> Nil,
) {
  use <- seconds(30)
  let sizes = [10, 20_000, 70_000, 100_000, 150_000, 200_000, 260_000, 400_000]
  let children =
    list.map(sizes, fn(size) {
      let #(peer, group) =
        shell(hangs)
        |> client.with_exit_grace(duration.seconds(1))
        |> start
      ask(peer, size)
      #(size, peer, group)
    })
  // The larger requests hold up their writer. The pipe and Erlang take the
  // others, which leaves nothing to wait for.
  list.each(children, fn(child) {
    let #(size, _, group) = child
    assert size < 100_000 || wait_until(50, fn() { writer_waits(group) })
  })
  process.sleep(1000)
  list.each(children, fn(child) { close(child.1) })
  process.sleep(7000)
  let left = list.filter(children, fn(child) { alive(child.2) })
  assert list.map(left, fn(child) { child.0 }) == []
}

/// Closing the client first bounds the end of a VM whose child reads nothing.
pub fn a_vm_ends_after_close_test_() -> #(Atom, Int, fn() -> Nil) {
  use <- seconds(40)
  let vm = start_vm("close_and_halt")
  let assert [group] = vm_groups(vm)
  assert exits_within(vm, 9000)
  assert wait_until_gone(group, 25)
}

/// Relay starts a small program to end the launcher. A VM that can start none
/// at that moment tries again.
pub fn a_vm_without_free_ports_ends_its_child_test_() -> #(
  Atom,
  Int,
  fn() -> Nil,
) {
  use <- seconds(40)
  let vm = start_vm("close_without_ports")
  let assert [group] = vm_groups(vm)
  let gone = wait_until_gone(group, 50)
  kill_vm(vm)
  assert gone
}

/// Runs in a VM of its own, which goes on.
pub fn close_without_ports() -> Nil {
  let #(peer, _) =
    shell(hangs)
    |> client.with_exit_grace(duration.seconds(1))
    |> start
  tell_groups()
  take_all_ports(1000)
  client.close(peer)
  process.sleep_forever()
}

/// When no program can be started at all, `close` gives up after five seconds.
/// The child then gets its time to finish once the VM has ended.
pub fn a_close_that_reaches_nobody_returns_after_five_seconds_test_() -> #(
  Atom,
  Int,
  fn() -> Nil,
) {
  use <- seconds(40)
  let vm = start_vm("close_without_ports_and_halt")
  let assert [group] = vm_groups(vm)
  assert !exits_within(vm, 4000)
  assert exits_within(vm, 3000)
  assert wait_until_gone(group, 25)
}

/// Runs in a VM of its own, which ends once `close` has returned.
pub fn close_without_ports_and_halt() -> Nil {
  let #(peer, _) =
    shell(hangs)
    |> client.with_exit_grace(duration.seconds(1))
    |> start
  tell_groups()
  take_all_ports(60_000)
  client.close(peer)
  halt()
}

/// A VM that ignores HUP, as one started with `nohup` does, starts programs that
/// ignore it too. The close still reaches the launcher.
pub fn a_vm_that_ignores_hup_ends_its_child_test_() -> #(Atom, Int, fn() -> Nil) {
  use <- seconds(40)
  let vm = start_vm_ignoring_hup("close_and_go_on")
  let assert [group] = vm_groups(vm)
  let gone = wait_until_gone(group, 50)
  kill_vm(vm)
  assert gone
}

/// Runs in a VM of its own, which goes on.
pub fn close_and_go_on() -> Nil {
  let #(peer, _) =
    shell(hangs)
    |> client.with_exit_grace(duration.seconds(1))
    |> start
  tell_groups()
  client.close(peer)
  process.sleep_forever()
}

/// The launcher is a shell script, and its own names are not the child's.
pub fn the_child_gets_every_variable_as_it_was_given_test() -> Nil {
  let done = new_file()
  let given = [#("grace", "g"), #("force", "f"), #("sleep", "s"), #("id", "i")]
  let #(peer, _) =
    client.command("/bin/sh", [
      "-c",
      "echo \"$grace $force $sleep $id\" >\"$0\"; cat >/dev/null",
      done,
    ])
    |> client.with_environment(given)
    |> start
  assert wait_until(25, fn() { read_file(done) == Ok("g f s i\n") })
  client.close(peer)
}

/// Bash as `/bin/sh` takes its options from this variable. Job control would put
/// the child in a group of its own. `errexit` would keep what a failed child
/// leaves behind for the whole grace.
pub fn shell_options_for_the_child_do_not_reach_the_launcher_test_() -> #(
  Atom,
  Int,
  fn() -> Nil,
) {
  use <- seconds(20)
  let start_with = fn(options, grace, script) {
    let id = new_file()
    let #(peer, _) =
      client.command("/bin/sh", ["-c", script, id])
      |> client.with_environment([#("SHELLOPTS", options)])
      |> client.with_exit_grace(duration.seconds(grace))
      |> start
    assert wait_until(25, fn() { result.is_ok(written_id(id)) })
    let assert Ok(id) = written_id(id)
    #(peer, id)
  }
  let #(hanging, hanging_id) =
    start_with("monitor", 1, "echo $$ >\"$0\"; exec sleep 60")
  let #(failing, left_id) =
    start_with("errexit", 60, "sleep 60 & echo $! >\"$0\"; sleep 1; exit 3")
  assert runs(hanging_id) && runs(left_id)
  close(hanging)
  assert wait_until(40, fn() { !runs(hanging_id) && !runs(left_id) })
  client.close(failing)
}

/// A file that no other run has written.
fn new_file() -> String {
  let #(seconds, nanoseconds) =
    timestamp.to_unix_seconds_and_nanoseconds(timestamp.system_time())
  string.join(
    ["build/child-life", int.to_string(seconds), int.to_string(nanoseconds)],
    "-",
  )
}

fn written_id(file: String) -> Result(Int, Nil) {
  use text <- result.try(result.replace_error(read_file(file), Nil))
  int.parse(string.trim(text))
}

/// Runs in a VM of its own.
pub fn close_and_halt() -> Nil {
  let #(peer, _) =
    shell(hangs)
    |> client.with_exit_grace(duration.seconds(1))
    |> start_stuck
  tell_groups()
  client.close(peer)
  halt()
}

pub fn a_child_that_exits_leaves_nothing_behind_test_() -> #(
  Atom,
  Int,
  fn() -> Nil,
) {
  use <- seconds(30)
  let #(peer, group) = start(shell(leaves))
  assert alive(group)
  assert wait_until_gone(group, 40)
  let assert Error(error) = client.discover(peer)
  let assert client.ClientClosed(client.NotSent) = client.reason(error)
  client.close(peer)
}

/// The child has exited, and what it left behind still holds its output. There is
/// no shell left to end, and `close` does not try for five seconds.
pub fn a_close_after_the_child_exits_returns_at_once_test_() -> #(
  Atom,
  Int,
  fn() -> Nil,
) {
  use <- seconds(30)
  let #(peer, group) = start(shell(leaves))
  assert wait_until(25, fn() { !runs(group) })
  assert alive(group)
  close(peer)
  assert wait_until_gone(group, 25)
}

/// A child that behaves gets its time, and one that hangs gets no more.
pub fn the_exit_grace_is_a_setting_test_() -> #(Atom, Int, fn() -> Nil) {
  use <- seconds(30)
  let done = new_file()
  let finishing_runs = done <> "-finishing"
  let quick_runs = done <> "-quick"
  let grace = client.with_exit_grace(_, duration.milliseconds(1500))
  let #(hanging, hanging_group) = start(grace(shell(hangs)))
  let #(finishing, finishing_group) =
    client.command("/bin/sh", [
      "-c",
      "echo runs >\"$1\"; cat >/dev/null; sleep 1; echo finished >\"$0\"",
      done,
      finishing_runs,
    ])
    |> grace
    |> start
  // This one ends with its input, so nothing of it stays for the ten seconds.
  let #(quick, quick_group) =
    client.command("/bin/sh", [
      "-c",
      "echo runs >\"$0\"; cat >/dev/null",
      quick_runs,
    ])
    |> start
  // A client that closes before its launcher has started the program leaves only
  // the launcher, which then keeps the whole grace.
  assert wait_until(25, fn() {
    list.all([finishing_runs, quick_runs], fn(file) {
      read_file(file) == Ok("runs\n")
    })
  })
  close(quick)
  close(hanging)
  close(finishing)
  assert wait_until_gone(quick_group, 20)
  assert wait_until_gone(hanging_group, 25)
  assert wait_until_gone(finishing_group, 25)
  assert read_file(done) == Ok("finished\n")
}

/// A server may stop reading and still finish its work.
pub fn a_child_that_closes_its_input_goes_on_test_() -> #(
  Atom,
  Int,
  fn() -> Nil,
) {
  use <- seconds(30)
  let #(peer, group) =
    shell("exec <&-; exec sleep 60")
    |> client.with_exit_grace(duration.seconds(1))
    |> start
  ask(peer, 100_000)
  process.sleep(6000)
  assert alive(group)
  close(peer)
  assert wait_until_gone(group, 30)
}

/// Answers each request with its own arguments, in an error message.
const tells_arguments =
  "
import json, sys
for line in sys.stdin:
    error = {'code': 1, 'message': json.dumps(sys.argv[1:])}
    answer = {'jsonrpc': '2.0', 'id': json.loads(line)['id'], 'error': error}
    print(json.dumps(answer), flush=True)
"

pub fn arguments_are_never_shell_text_test() -> Nil {
  let arguments = ["", "two words", "$(exit 1)", "a'b\"c", "*", "-e", "x;y\nz"]
  let assert Ok(peer) =
    client.command("python3", ["-c", tells_arguments, ..arguments])
    |> client.stdio
    |> client.connect
  let assert Error(error) = client.discover(peer)
  let assert client.RpcError(1, message, _) = client.reason(error)
  assert json.parse(message, decode.list(decode.string)) == Ok(arguments)
  client.close(peer)
}

pub fn a_file_that_nobody_may_execute_is_refused_test() -> Nil {
  let assert Error(error) =
    client.command("./test/fixtures/stdio/scripted-peer.py", [])
    |> client.stdio
    |> client.connect
  assert client.reason(error) == client.ConnectFailed
}
