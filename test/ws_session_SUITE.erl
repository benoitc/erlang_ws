%% @doc End-to-end session tests over a gen_tcp loopback.
%%
%% We drive the server side through `ws:accept/5' on an accepted
%% `gen_tcp' socket, and the client side as a raw socket speaking
%% RFC 6455 bytes. This exercises `ws_frame' + `ws_session' +
%% `ws_transport_gen_tcp' together without requiring the client code
%% path (that is covered separately by `ws_client_SUITE').
-module(ws_session_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1,
         init_per_testcase/2, end_per_testcase/2]).

-export([echo_text/1,
         echo_binary/1,
         echo_large_binary/1,
         ping_gets_pong/1,
         orderly_client_close/1,
         server_initiated_close/1,
         fragmented_text/1,
         bad_utf8_text/1,
         bad_utf8_lead_then_ascii/1,
         oversize_frame/1,
         handler_info_send/1,
         idle_timeout_closes_session/1,
         early_info_delivered_after_open/1,
         early_info_order_and_coalesced_frame/1,
         early_call_answered_after_open/1,
         close_in_ready_wait_stops_cleanly/1,
         stop_in_ready_wait_stops_cleanly/1,
         invalid_close_code_sent_as_protocol_error/1,
         init_bad_return_refused/1,
         init_stop_with_state_calls_terminate/1]).

all() ->
    [echo_text,
     echo_binary,
     echo_large_binary,
     ping_gets_pong,
     orderly_client_close,
     server_initiated_close,
     fragmented_text,
     bad_utf8_text,
     bad_utf8_lead_then_ascii,
     oversize_frame,
     handler_info_send,
     idle_timeout_closes_session,
     early_info_delivered_after_open,
     early_info_order_and_coalesced_frame,
     early_call_answered_after_open,
     close_in_ready_wait_stops_cleanly,
     stop_in_ready_wait_stops_cleanly,
     invalid_close_code_sent_as_protocol_error,
     init_bad_return_refused,
     init_stop_with_state_calls_terminate].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ws),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(ws).

init_per_testcase(_TC, Config) ->
    {Server, Port} = start_listener(self()),
    [{listener, Server}, {port, Port} | Config].

end_per_testcase(_TC, Config) ->
    Pid = ?config(listener, Config),
    try unlink(Pid) catch _:_ -> ok end,
    try exit(Pid, shutdown) catch _:_ -> ok end,
    ok.

%% ---------------------------------------------------------------------
%% Test bodies

echo_text(Config) ->
    {ok, Sock} = connect(Config),
    send_frame(Sock, {text, <<"hello">>}),
    {text, <<"hello">>} = recv_frame(Sock),
    ok = gen_tcp:close(Sock).

echo_binary(Config) ->
    {ok, Sock} = connect(Config),
    send_frame(Sock, {binary, <<1, 2, 3, 4, 5>>}),
    {binary, <<1, 2, 3, 4, 5>>} = recv_frame(Sock),
    ok = gen_tcp:close(Sock).

echo_large_binary(Config) ->
    {ok, Sock} = connect(Config),
    Data = crypto:strong_rand_bytes(200000),
    send_frame(Sock, {binary, Data}),
    {binary, Got} = recv_frame(Sock),
    ?assertEqual(Data, Got),
    ok = gen_tcp:close(Sock).

ping_gets_pong(Config) ->
    {ok, Sock} = connect(Config),
    send_frame(Sock, {ping, <<"p">>}),
    {pong, <<"p">>} = recv_frame(Sock),
    ok = gen_tcp:close(Sock).

orderly_client_close(Config) ->
    {ok, Sock} = connect(Config),
    send_frame(Sock, {close, 1000, <<>>}),
    %% Server echoes a close frame.
    {close, 1000, <<>>} = recv_frame(Sock),
    ok = gen_tcp:close(Sock).

server_initiated_close(Config) ->
    {ok, Sock} = connect(Config),
    Pid = wait_for_session(),
    ws_session:close(Pid, 1000, <<"bye">>),
    {close, 1000, <<"bye">>} = recv_frame(Sock),
    %% Echo close back.
    send_frame(Sock, {close, 1000, <<>>}),
    ok = gen_tcp:close(Sock).

fragmented_text(Config) ->
    {ok, Sock} = connect(Config),
    %% opcode=text FIN=0 "he"
    MaskKey1 = 16#01020304,
    send_raw(Sock,
        <<0:1, 0:3, 1:4, 1:1, 2:7, MaskKey1:32,
          (ws_frame:mask(<<"he">>, MaskKey1))/binary>>),
    %% opcode=cont FIN=1 "llo"
    MaskKey2 = 16#0a0b0c0d,
    send_raw(Sock,
        <<1:1, 0:3, 0:4, 1:1, 3:7, MaskKey2:32,
          (ws_frame:mask(<<"llo">>, MaskKey2))/binary>>),
    {text, <<"hello">>} = recv_frame(Sock),
    ok = gen_tcp:close(Sock).

bad_utf8_text(Config) ->
    {ok, Sock} = connect(Config),
    MaskKey = 16#00000000,
    Bad = ws_frame:mask(<<16#F4, 16#90, 16#80, 16#80>>, MaskKey),
    send_raw(Sock, <<1:1, 0:3, 1:4, 1:1, 4:7, MaskKey:32, Bad/binary>>),
    %% Server must respond with a close frame code 1007 and close the socket.
    {close, 1007, _} = recv_frame(Sock),
    _ = recv_eof(Sock),
    ok.

bad_utf8_lead_then_ascii(Config) ->
    %% A multi-byte lead followed by an ASCII byte is invalid UTF-8 and
    %% must close with 1007 (regression: this used to crash the session).
    {ok, Sock} = connect(Config),
    MaskKey = 16#00000000,
    Bad = ws_frame:mask(<<16#C2, 16#41>>, MaskKey),
    send_raw(Sock, <<1:1, 0:3, 1:4, 1:1, 2:7, MaskKey:32, Bad/binary>>),
    {close, 1007, _} = recv_frame(Sock),
    _ = recv_eof(Sock),
    ok.

idle_timeout_closes_session(Config) ->
    %% No inbound frame within idle_timeout: server closes with 1001 and
    %% (close_timeout being short too) drops the socket without an echo.
    {ok, Sock} = connect_with(Config,
        #{idle_timeout => 300, close_timeout => 300}),
    {close, 1001, _} = recv_frame(Sock),
    _ = recv_eof(Sock),
    ok.

oversize_frame(Config) ->
    %% Session is configured with max_frame=1024; a 2KB frame must be rejected.
    {ok, Sock} = connect_with(Config, #{parser_opts => #{max_frame => 1024}}),
    MaskKey = 0,
    Payload = binary:copy(<<"x">>, 2048),
    Masked = ws_frame:mask(Payload, MaskKey),
    send_raw(Sock,
        <<1:1, 0:3, 2:4, 1:1, 126:7, 2048:16, MaskKey:32, Masked/binary>>),
    {close, 1009, _} = recv_frame(Sock),
    _ = recv_eof(Sock),
    ok.

handler_info_send(Config) ->
    {ok, Sock} = connect(Config),
    Pid = wait_for_session(),
    Pid ! {send, {text, <<"from-info">>}},
    {text, <<"from-info">>} = recv_frame(Sock),
    ok = gen_tcp:close(Sock).

%% ---------------------------------------------------------------------
%% Events that reach the session between the end of the handler's
%% init/2 and `ws_session:activate/1' (the `ready_wait' state). These
%% start the session directly so the test decides when it activates.

early_info_delivered_after_open(_Config) ->
    %% The handler's init/2 has another process message the session at
    %% once; the message must reach handle_info/2 once the session opens.
    {Client, Server} = socket_pair(),
    Pid = start_early(Server, [hello_early], #{}),
    activate(Pid, Server),
    ?assertEqual([{info, hello_early}], collect(1)),
    ok = gen_tcp:close(Client).

early_info_order_and_coalesced_frame(_Config) ->
    %% Two early messages keep their order, and they come after the
    %% bytes coalesced with the handshake but before a frame the client
    %% sent right after the 101.
    {Client, Server} = socket_pair(),
    Coalesced = iolist_to_binary(
                  ws_frame:encode({text, <<"coalesced">>}, client)),
    Pid = start_early(Server, [first, second],
                      #{initial_data => Coalesced}),
    send_frame(Client, {text, <<"next">>}),
    activate(Pid, Server),
    ?assertEqual([{text, <<"coalesced">>},
                  {info, first},
                  {info, second},
                  {text, <<"next">>}],
                 collect(4)),
    ok = gen_tcp:close(Client).

early_call_answered_after_open(_Config) ->
    %% A call made before activation is answered once the session opens,
    %% and the session keeps working.
    {Client, Server} = socket_pair(),
    Pid = start_early(Server, [], #{}),
    ReqId = gen_statem:send_request(Pid, ping),
    activate(Pid, Server),
    ?assertEqual({reply, {error, unknown_call}},
                 gen_statem:wait_response(ReqId, 2000)),
    send_frame(Client, {text, <<"alive">>}),
    ?assertEqual({text, <<"alive">>}, recv_frame(Client)),
    ok = gen_tcp:close(Client).

close_in_ready_wait_stops_cleanly(_Config) ->
    %% Closed before activation, with an early message and a call still
    %% pending: the close handshake completes once the embedder activates
    %% the session (well before close_timeout), the call is answered, and
    %% the early message is dropped since the session is closing.
    {Client, Server} = socket_pair(),
    Pid = start_early(Server, [late_info], #{close_timeout => 10000}),
    MRef = monitor(process, Pid),
    ReqId = gen_statem:send_request(Pid, ping),
    ok = ws_session:close(Pid, 1000, <<"bye">>),
    activate(Pid, Server),
    ?assertEqual({close, 1000, <<"bye">>}, recv_frame(Client)),
    send_frame(Client, {close, 1000, <<>>}),
    receive
        {'DOWN', MRef, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    after 2000 ->
        error(session_still_running)
    end,
    ?assertEqual({reply, {error, unknown_call}},
                 gen_statem:wait_response(ReqId, 0)),
    receive {ws_test, {terminate, _}} -> ok
    after 1000 -> error(no_terminate)
    end,
    ?assertEqual([], collect(1, 100)),
    ok = gen_tcp:close(Client).

stop_in_ready_wait_stops_cleanly(_Config) ->
    %% The embedder gives up before activation (as `ws:accept' does when
    %% controlling_process fails): pending events go with the process.
    {Client, Server} = socket_pair(),
    Pid = start_early(Server, [late_info], #{}),
    ReqId = gen_statem:send_request(Pid, ping),
    ok = ws_session:stop(Pid),
    ?assertMatch({error, {_, Pid}}, gen_statem:wait_response(ReqId, 1000)),
    ?assertEqual([{terminate, normal}], collect(1)),
    ?assertEqual([], collect(1, 100)),
    ok = gen_tcp:close(Client),
    ok = gen_tcp:close(Server).

%% ---------------------------------------------------------------------
%% Close codes the application passes and stops from init/2.

invalid_close_code_sent_as_protocol_error(Config) ->
    %% RFC 6455 section 7.4.1: 1005 must never be sent in a close frame.
    %% The session sends 1002 instead, keeping the reason.
    {ok, Sock} = connect(Config),
    Pid = wait_for_session(),
    ok = ws_session:close(Pid, 1005, <<"bye">>),
    ?assertEqual({close, 1002, <<"bye">>}, recv_frame(Sock)),
    ok = gen_tcp:close(Sock).

init_bad_return_refused(_Config) ->
    %% A return outside the callback type, here `{stop, Reason}': the
    %% session does not start, the stream is closed, and terminate/2 is
    %% not called since there is no handler state.
    {Client, Server} = socket_pair(),
    HOpts = #{shape => bad, notify => self()},
    ?assertEqual({error, {bad_return_value, {stop, rejected_by_handler}}},
                 ws_session:start(init_stop_opts(Server, HOpts))),
    ?assertEqual({error, closed}, gen_tcp:recv(Client, 0, 1000)),
    ?assertEqual([], collect(1, 100)),
    ok = gen_tcp:close(Client).

init_stop_with_state_calls_terminate(_Config) ->
    %% {stop, Reason, State}: same, and terminate/2 gets that state.
    {Client, Server} = socket_pair(),
    HOpts = #{notify => self()},
    ?assertEqual({error, rejected_by_handler},
                 ws_session:start(init_stop_opts(Server, HOpts))),
    ?assertEqual({error, closed}, gen_tcp:recv(Client, 0, 1000)),
    ?assertEqual([{terminate, rejected_by_handler, HOpts}], collect(1)),
    ok = gen_tcp:close(Client).

%% ---------------------------------------------------------------------
%% Helpers: raw listener that, for each accepted connection, spawns a
%% session wired to a `ws_test_handler' set to echo mode.

connect(Config) -> connect_with(Config, #{}).

connect_with(Config, SessionOpts) ->
    Port = ?config(port, Config),
    put(session_opts, SessionOpts),
    put(listener_feedback, self()),
    %% Re-send options to the listener via the session_opts test ETS hack:
    %% simpler: we restart the listener for custom opts.
    Pid = ?config(listener, Config),
    Pid ! {configure, SessionOpts, self()},
    receive configured -> ok after 1000 -> error(configure_timeout) end,
    {ok, Sock} = gen_tcp:connect({127,0,0,1}, Port, [binary, {active, false}, {packet, 0}]),
    {ok, Sock}.

send_raw(Sock, Data) ->
    ok = gen_tcp:send(Sock, iolist_to_binary(Data)).

send_frame(Sock, Frame) ->
    send_raw(Sock, ws_frame:encode(Frame, client)).

recv_frame(Sock) ->
    recv_frame(Sock, ws_frame:init_parser(#{role => client}), 2000).

recv_frame(Sock, Parser, Timeout) ->
    case gen_tcp:recv(Sock, 0, Timeout) of
        {ok, Bin} ->
            case ws_frame:parse(Parser, Bin) of
                {ok, [], P} -> recv_frame(Sock, P, Timeout);
                {ok, [Msg | _], _} -> Msg;
                {error, R, _} -> {error, R}
            end;
        {error, closed} ->
            {error, closed};
        Err -> Err
    end.

recv_eof(Sock) ->
    case gen_tcp:recv(Sock, 0, 1000) of
        {error, closed} -> ok;
        Other -> Other
    end.

socket_pair() ->
    Opts = [binary, {active, false}, {packet, 0}],
    {ok, L} = gen_tcp:listen(0, [{ip, {127,0,0,1}} | Opts]),
    {ok, Port} = inet:port(L),
    {ok, Client} = gen_tcp:connect({127,0,0,1}, Port, Opts),
    {ok, Server} = gen_tcp:accept(L, 2000),
    ok = gen_tcp:close(L),
    {Client, Server}.

%% Start a server session on `Server' with `early_info_handler', and
%% return once the handler's helper has sent the `Early' messages (the
%% session is still in `ready_wait').
start_early(Server, Early, Extra) ->
    HOpts = #{mode => echo, notify => self(), early => Early},
    {ok, Pid} = ws_session:start(maps:merge(Extra,
        #{transport => ws_transport_gen_tcp, handle => Server,
          role => server, handler => early_info_handler,
          handler_opts => HOpts})),
    receive {ws_test, {init, _}} -> ok after 2000 -> error(no_init) end,
    receive {ws_test, early_sent} -> ok after 2000 -> error(no_early) end,
    Pid.

init_stop_opts(Server, HOpts) ->
    #{transport => ws_transport_gen_tcp, handle => Server, role => server,
      handler => stop_on_init_handler, handler_opts => HOpts}.

%% What `ws:accept' does once the session is started.
activate(Pid, Server) ->
    ok = gen_tcp:controlling_process(Server, Pid),
    ok = ws_session:activate(Pid).

%% The next `N' handler notifications, fewer if they stop coming.
collect(N) -> collect(N, 2000).

collect(0, _Timeout) -> [];
collect(N, Timeout) ->
    receive
        {ws_test, Msg} -> [Msg | collect(N - 1, Timeout)]
    after Timeout -> []
    end.

wait_for_session() ->
    receive
        {ws_test_session, Pid} -> Pid
    after 2000 ->
        error(timeout_waiting_for_session)
    end.

start_listener(ParentPid) ->
    Parent = self(),
    Pid = spawn_link(fun() ->
        {ok, Listen} = gen_tcp:listen(0,
            [binary, {active, false}, {reuseaddr, true}, {packet, 0}]),
        {ok, Port} = inet:port(Listen),
        Parent ! {ready, Port},
        listener_loop(Listen, ParentPid, #{})
    end),
    Port = receive {ready, P} -> P after 2000 -> error(listener_not_ready) end,
    {Pid, Port}.

listener_loop(Listen, TestPid, Opts) ->
    %% Check for configure messages without blocking too long.
    Opts1 = receive
        {configure, NewOpts, From} ->
            From ! configured,
            NewOpts
    after 0 -> Opts
    end,
    case gen_tcp:accept(Listen, 200) of
        {ok, Sock} ->
            handle_accepted(Sock, TestPid, Opts1),
            listener_loop(Listen, TestPid, Opts1);
        {error, timeout} ->
            listener_loop(Listen, TestPid, Opts1);
        {error, closed} ->
            ok
    end.

handle_accepted(Sock, TestPid, Opts) ->
    TransportMod = ws_transport_gen_tcp,
    HandlerOpts = #{mode => echo, notify => TestPid},
    AcceptOpts = maps:with([parser_opts, idle_timeout, close_timeout], Opts),
    case ws:accept(TransportMod, Sock, #{}, ws_test_handler,
                   HandlerOpts, AcceptOpts) of
        {ok, Pid} ->
            TestPid ! {ws_test_session, Pid};
        {error, Reason} ->
            TestPid ! {ws_test_error, Reason},
            gen_tcp:close(Sock)
    end.
