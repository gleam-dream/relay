%% Operating-system processes, as the child life tests see them.
-module(relay_child_life_ffi).
-export([groups/0, alive/1, unwritten/1, exits_within/2, start_vm/1, vm_groups/1, kill_vm/1, tell_groups/0]).

%% Erlang starts each program as the leader of a process group of its own, so
%% the program's id is also the id of the group that holds all it started.
groups() ->
    [Id || Port <- erlang:ports(),
           {name, Name} <- [erlang:port_info(Port, name)],
           Name =/= "forker",
           {os_pid, Id} <- [erlang:port_info(Port, os_pid)]].

%% Whether any process of this group is left.
alive(Group) ->
    os:cmd("kill -0 -" ++ integer_to_list(Group) ++ " 2>/dev/null && echo yes") =/= "".

unwritten(Group) ->
    [Port] = [Port || Port <- erlang:ports(), erlang:port_info(Port, os_pid) =:= {os_pid, Group}],
    {queue_size, Size} = erlang:port_info(Port, queue_size),
    Size.

exits_within(Port, Ms) ->
    receive {Port, {exit_status, _}} -> true after Ms -> false end.

%% Runs Function of the test module in a VM of its own.
start_vm(Function) ->
    Paths = lists:append([["-pa", Path] || Path <- code:get_path(), filelib:is_dir(Path)]),
    %% In a process of its own, because output waits until `-eval` is done.
    Call = "spawn(fun 'relay@stdio_child_life_test':" ++ binary_to_list(Function) ++ "/0).",
    erlang:open_port(
        {spawn_executable, os:find_executable("erl")},
        [stream, binary, use_stdio, exit_status,
         {args, ["-noshell", "-noinput"] ++ Paths ++ ["-eval", Call]}]
    ).

%% In that VM: names its groups to the VM that started it.
tell_groups() ->
    io:format("groups ~w~n", [groups()]),
    nil.

vm_groups(Port) ->
    vm_groups(Port, <<>>).

vm_groups(Port, Seen) ->
    receive
        {Port, {data, Data}} ->
            All = <<Seen/binary, Data/binary>>,
            case re:run(All, "groups \\[([0-9,]+)\\]\n", [{capture, [1], list}]) of
                {match, [Text]} ->
                    [list_to_integer(Id) || Id <- string:split(Text, ",", all)];
                nomatch -> vm_groups(Port, All)
            end
    after 20000 -> error({no_groups, Seen})
    end.

kill_vm(Port) ->
    {os_pid, Id} = erlang:port_info(Port, os_pid),
    os:cmd("kill -KILL " ++ integer_to_list(Id)),
    receive {Port, {exit_status, _}} -> nil after 5000 -> error(vm_still_runs) end.
