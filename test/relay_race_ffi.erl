-module(relay_race_ffi).
-export([drain/0, links/1, silent_listener/0]).

%% Drops messages an earlier test left in the shared test process, so a
%% test's mailbox check sees only its own messages.
drain() ->
    receive _ -> drain()
    after 0 -> nil
    end.

links(Process) ->
    {links, Links} = process_info(Process, links),
    [Pid || Pid <- Links, is_pid(Pid)].

%% The kernel completes the connection; nobody reads from it.
silent_listener() ->
    {ok, Socket} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Socket),
    {Port, fun() -> gen_tcp:close(Socket), nil end}.
