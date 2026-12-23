# End a stdio child with its client

<a id="adr-0021"></a>

## Decision

Relay starts a stdio child through a small fixed `/bin/sh` script, the
launcher. The launcher ends the child and everything the child started when:

- the input ends, because the client was closed or its owner is gone;
- the VM is gone, however it ended;
- the child exits by itself and leaves programs behind.

In the first two cases the child gets time to finish: ten seconds, or what
`client.with_exit_grace` says. Then its process group gets `TERM`, and two
seconds later `KILL`. In the last case `TERM` goes out at once.

`client.close` returns at once and does not wait for any of this.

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

Erlang makes each program the leader of a process group of its own. The launcher
signals its own group, so it needs no process id, and no signal can reach another
program. There is one exception. Bytes that the pipe has not taken keep it open,
and hide the end of the input. Relay then ends the launcher's shell by its id.
That id is also the id of the group, and the copier that waits on the full pipe is
still in the group, so the system cannot give the id to another program.

## Consequences

- Each child has three or four small helper processes, one of which runs `sleep`
  every second, and each request is copied once more.
- After `close` the old child can run beside a new one for about 12 seconds, or
  a second longer when a request was stuck in the pipe.
- The child sees the extra variables `PWD`, `SHLVL` and, on some systems, `_`.
- An executable text file without a `#!` line now runs as a shell script. Before,
  it could not be started.
- A program that leaves the process group, as a daemon does, is not reached.
- On Windows, and without `/bin/sh`, `cat` or `sleep`, the program is started
  by itself as before.
- When the VM ends with `halt` or `init:stop` while a request is stuck in the
  pipe, it waits until the child ends. Closing the client first bounds that wait.

A launcher in C would need a build for each platform. A script in `priv` would be
missing in an escript, so the text is part of the module.

## Verification

- `nothing_outlives_its_client_test_` uses the default limits. It closes a child
  that ignores its input, one whose own child ignores `TERM`, and one with a
  request stuck in the pipe, and it kills a VM that has the last two. All still
  run after 8 seconds. After 15, no process of their groups is left.
- `a_child_that_exits_leaves_nothing_behind_test_` covers the child that exits.
- `the_exit_grace_is_a_setting_test_` sees a child finish its work in time.
- `arguments_are_never_shell_text_test` passes arguments that a shell would
  change.
- Windows is not tested.
