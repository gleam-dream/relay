# End a stdio child with its client

<a id="adr-0022"></a>

## Decision

Relay starts a stdio child through a small fixed `/bin/sh` script, the
launcher. The launcher ends the child and everything the child started when:

- the client was closed, or its owner is gone;
- the VM is gone, however it ended;
- the child exits by itself and leaves programs behind.

In the first two cases the child gets time to finish: ten seconds, or what
`client.with_exit_grace` says. Then its process group gets `TERM`, and two
seconds later `KILL`. In the last case `TERM` goes out at once.

The grace is a setting of `client.Command`, which only `client.stdio` takes. So
are the other settings that only a stdio child has. An HTTP or in-process client
cannot be given them.

`client.close` returns once the launcher knows, which takes a few milliseconds,
or up to five seconds when the system can start no program.
It never waits for the child.

The command and its arguments are passed to the script as arguments. They are
never read as shell text. This keeps the reason for the older rule that a child
is started directly.

This supersedes the consequence in
[ADR 0020](0020-give-each-connection-one-owner-of-its-exchanges.md) that
`client.close` does not kill the child. The rest of ADR 0020 stands.

## Rationale

Relay starts the program and is the only one who can talk to it. Once the pipes
are closed nobody can use the program, so it has no reason to run. A program that
did not watch its input stayed for good, and with it all it had started.

Relay cannot do this from inside the VM: a VM that is killed does nothing more.
Something outside must watch.

The launcher watches two processes and not the input. One is the parent, which
goes with the VM. The other is the launcher's own shell, which Relay ends when the
client closes. The child reads its input itself. A part of the launcher that
Relay does not end waits for the child, and cleans up as soon as it exits.

Erlang makes each program the leader of a process group of its own. The launcher
signals its own group, so it needs no process id, and those signals cannot reach
another program. Relay's signal to the shell does use a process id, which is also
the id of the group. When the child exits by itself, the group stays for two more
seconds. By then Relay has read the exit status and sends no signal. A small
program sends the signal. When the system cannot start one, Relay tries again for
five seconds.

That signal is `KILL`. A program ignores the signals that its parent ignored when
it started, so under `nohup` the shell ignores `HUP`. It would then stay, and the
launcher would not see that the client closed.

In a container the first process may never wait for a parent that has ended. The
launcher therefore reads the state of the parent from `/proc`, where there is one.

## Rejected

- Copy the input with `cat` and see it end. A copier that waits for a child which
  reads nothing does not see the end. A request of 70 to 150 kB on macOS then kept
  the child for good, because Erlang had nothing left to write and saw no problem.
- A launcher in C needs a build for each platform.
- A script in `priv` would be missing in an escript, so the text is part of the
  module.

## Consequences

- Each child has four small helper processes, one of which runs `sleep` every
  second. They end within two seconds of the child.
- After `close` the old child can run beside a new one for about 13 seconds: up to
  one second until the launcher looks, ten seconds of grace, and two until `KILL`.
- The child sees the extra variables `PWD`, `SHLVL` and, on some systems, `_`. The
  launcher sets none of its own, so it replaces no variable that the child was given.
  One exception: where `/bin/sh` is Bash, it rewrites `SHELLOPTS`.
- When the system can start no program for the whole five seconds after `close`, a
  child that does not watch its input stays until the VM ends.
- An executable text file without a `#!` line now runs as a shell script. Before,
  it could not be started.
- A program that leaves the process group, as a daemon does, is not reached.
- On Windows, and without `/bin/sh` or `sleep`, the program is started by itself as
  before.
- When the VM ends with `halt` or `init:stop` while a request is stuck in the
  pipe, it waits until the child ends. Closing the client first bounds that wait.

## Verification

- `nothing_outlives_its_client_test_` uses the default limits. It closes a child
  that ignores its input, one whose own child ignores `TERM`, and one with a
  request stuck in the pipe, and it kills a VM that has the last two. All still
  run after 8 seconds. After 15, no process of their groups is left.
- `a_request_of_any_size_does_not_keep_the_child_test_` closes clients whose child
  has read nothing of a request of 10 bytes to 400 kB.
- `a_vm_ends_after_close_test_` closes such a client and halts the VM at once.
- `a_vm_that_ignores_hup_ends_its_child_test_` closes a client in a VM started as
  `nohup` does.
- `a_vm_without_free_ports_ends_its_child_test_` closes one in a VM that can start
  no program for a second.
- `a_close_that_reaches_nobody_returns_after_five_seconds_test_` closes one in a VM
  that can start no program at all.
- `a_close_after_the_child_exits_returns_at_once_test_` closes one whose child has
  exited and left a program behind.
- `a_child_that_exits_leaves_nothing_behind_test_` covers the child that exits, and
  `a_child_that_closes_its_input_goes_on_test_` the one that only stops reading.
- `the_exit_grace_is_a_setting_test_` sees a child finish its work in time.
- `stdio_config_validates_and_hides_its_command_test` sees `connect` refuse a
  negative grace. The compile fixture `exit_grace_on_http` shows that an HTTP
  configuration takes none.
- `arguments_are_never_shell_text_test` passes arguments that a shell would
  change.
- Windows is not tested.
