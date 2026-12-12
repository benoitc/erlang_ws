%% @doc Test handler whose init/2 makes another process message the
%% session at once, before the embedder activates it (the pattern of a
%% handler registering with a server that answers with `Pid ! Msg').
%%
%% HandlerOpts: `#{notify := Pid, early := [Msg]}'. The helper sends
%% every `Msg' to the session, then `{ws_test, early_sent}' to `notify'.
%% Every other callback is `ws_test_handler''s.
-module(early_info_handler).
-behaviour(ws_handler).

-export([init/2, handle_in/2, handle_info/2, terminate/2]).

init(Req, #{notify := Notify, early := Msgs} = Opts) ->
    Session = self(),
    _ = spawn(fun() ->
        _ = [Session ! M || M <- Msgs],
        Notify ! {ws_test, early_sent}
    end),
    ws_test_handler:init(Req, Opts).

handle_in(Msg, State) -> ws_test_handler:handle_in(Msg, State).

handle_info(Msg, State) -> ws_test_handler:handle_info(Msg, State).

terminate(Reason, State) -> ws_test_handler:terminate(Reason, State).
