%% Operating-system processes, as the child life tests see them.
-module(relay_child_life_ffi).
-export([groups/0, alive/1, runs/1, writer_waits/1, exits_within/2, start_vm/1, start_vm_ignoring_hup/1, vm_groups/1, kill_vm/1, tell_groups/0, take_all_ports/1]).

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

runs(Id) ->
    os:cmd("kill -0 " ++ integer_to_list(Id) ++ " 2>/dev/null && echo yes") =/= "".

%% Whether the process that writes to this child is suspended by its full pipe.
%% The process that owns the port started the writer.
writer_waits(Group) ->
    [Port] = [Port || Port <- erlang:ports(), erlang:port_info(Port, os_pid) =:= {os_pid, Group}],
    {connected, Owner} = erlang:port_info(Port, connected),
    lists:any(
        fun(Pid) ->
            erlang:process_info(Pid, [parent, status]) =:= [{parent, Owner}, {status, suspended}]
        end,
        erlang:processes()
    ).

exits_within(Port, Ms) ->
    receive {Port, {exit_status, _}} -> true after Ms -> false end.

%% Runs Function of the test module in a VM of its own.
start_vm(Function) ->
    start_vm(os:find_executable("erl"), [], Function).

%% As `nohup` starts a program: it ignores HUP, and so does all that it starts.
start_vm_ignoring_hup(Function) ->
    Ignore = ["-c", "trap '' HUP; exec \"$@\"", "sh", os:find_executable("erl")],
    start_vm("/bin/sh", Ignore, Function).

start_vm(Executable, First, Function) ->
    Paths = lists:append([["-pa", Path] || Path <- code:get_path(), filelib:is_dir(Path)]),
    %% In a process of its own, because output waits until `-eval` is done.
    Call = "spawn(fun 'relay@stdio_child_life_test':" ++ binary_to_list(Function) ++ "/0).",
    erlang:open_port(
        {spawn_executable, Executable},
        [stream, binary, use_stdio, exit_status,
         {args, First ++ ["+Q", "1024", "-noshell", "-noinput"] ++ Paths ++ ["-eval", Call]}]
    ).

%% In that VM: names its groups to the VM that started it.
tell_groups() ->
    io:format("groups ~w~n", [groups()]),
    nil.

%% Leaves this VM without a free port, so that it can start no program, for Ms.
take_all_ports(Ms) ->
    Caller = self(),
    Taker = spawn(fun() ->
        take_ports(),
        Caller ! {taken, self()},
        timer:sleep(Ms)
    end),
    receive {taken, Taker} -> nil end.

take_ports() ->
    try erlang:open_port({spawn_driver, "ram_file_drv"}, []) of
        _ -> take_ports()
    catch
        error:system_limit -> ok
    end.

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
