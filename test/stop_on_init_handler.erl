%% @doc Handler whose init/2 refuses the connection.
%%
%% By default init/2 returns `{stop, rejected_by_handler, Opts}'. With
%% `#{notify := Pid}' terminate/2 is reported to `Pid' as
%% `{ws_test, {terminate, Reason, State}}'. With `#{shape := bad}' it
%% returns the unsupported `{stop, rejected_by_handler}' instead.
-module(stop_on_init_handler).
-behaviour(ws_handler).

-export([init/2, handle_in/2, handle_info/2, terminate/2]).

init(_Req, #{shape := bad}) ->
    %% Not a valid return: deliberately outside the callback type.
    erlang:list_to_tuple([stop, rejected_by_handler]);
init(_Req, Opts) ->
    {stop, rejected_by_handler, Opts}.

handle_in(_, State) -> {ok, State}.
handle_info(_, State) -> {ok, State}.

terminate(Reason, #{notify := Pid} = State) ->
    Pid ! {ws_test, {terminate, Reason, State}},
    ok;
terminate(_, _) -> ok.
