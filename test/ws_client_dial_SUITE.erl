%% @doc How `ws_client' reaches a host: resolving a name over both
%% address families, falling back between addresses, `tcp_opts', and
%% the TLS certificate check against the name when connected by
%% address.
%%
%% Names are served from the VM's hosts table (`inet_db', lookup
%% `[file]') so nothing leaves the host:
%%   v6only.test -> ::1
%%   both.test   -> ::1 and 127.0.0.1
%%   nowhere.test   (absent)
-module(ws_client_dial_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("public_key/include/public_key.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).

-export([ipv6_only_name_ws/1,
         ipv6_only_name_wss/1,
         wss_checks_certificate_against_name/1,
         both_families_prefers_ipv6/1,
         both_families_falls_back_to_ipv4/1,
         name_that_does_not_resolve/1,
         tcp_opts_family_wins/1,
         tcp_opts_reach_the_socket/1,
         ssl_opts_inet6_still_works/1,
         ssl_opts_socket_options_still_apply/1,
         family_option_wins/1,
         happy_eyeballs_off_tries_in_turn/1]).

-define(V6, {0,0,0,0,0,0,0,1}).
-define(V4, {127,0,0,1}).

all() ->
    [ipv6_only_name_ws,
     ipv6_only_name_wss,
     wss_checks_certificate_against_name,
     both_families_prefers_ipv6,
     both_families_falls_back_to_ipv4,
     name_that_does_not_resolve,
     tcp_opts_family_wins,
     tcp_opts_reach_the_socket,
     ssl_opts_inet6_still_works,
     ssl_opts_socket_options_still_apply,
     family_option_wins,
     happy_eyeballs_off_tries_in_turn].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ws),
    {ok, _} = application:ensure_all_started(ssl),
    case gen_tcp:listen(0, [{ip, ?V6}]) of
        {ok, L} ->
            ok = gen_tcp:close(L),
            Lookup = inet_db:res_option(lookup),
            ok = inet_db:set_lookup([file]),
            ok = inet_db:add_host(?V6, ["v6only.test", "both.test"]),
            ok = inet_db:add_host(?V4, ["both.test"]),
            [{lookup, Lookup} | Config];
        {error, Reason} ->
            {skip, {no_ipv6_loopback, Reason}}
    end.

end_per_suite(Config) ->
    ok = inet_db:del_host(?V6),
    ok = inet_db:del_host(?V4),
    ok = inet_db:set_lookup(?config(lookup, Config)),
    ok.

%% ---------------------------------------------------------------------
%% Tests

ipv6_only_name_ws(_Config) ->
    {Server, Port} = server(v6, ?V6, 0, #{}),
    try
        {ok, Conn} = connect(<<"ws">>, <<"v6only.test">>, Port, #{}),
        %% Connected to ::1, but the request still names the host.
        {v6, #{headers := Hdrs}} = landed_on_req(),
        ?assertEqual(iolist_to_binary(["v6only.test:",
                                       integer_to_list(Port)]),
                     header(<<"host">>, Hdrs)),
        echo(Conn)
    after
        ws_h1_tcp_server:stop(Server)
    end.

ipv6_only_name_wss(_Config) ->
    #{server := TlsOpts, cacerts := CA} = certs("v6only.test"),
    {Server, Port} = server(v6, ?V6, 0, #{tls => TlsOpts}),
    try
        {ok, Conn} = connect(<<"wss">>, <<"v6only.test">>, Port,
                             #{ssl_opts => [{cacerts, CA}]}),
        ?assertEqual(v6, landed_on()),
        echo(Conn)
    after
        ws_h1_tcp_server:stop(Server)
    end.

wss_checks_certificate_against_name(_Config) ->
    %% Connected by address, the certificate is still checked against
    %% the name in the URL: one issued for another name is refused.
    #{server := TlsOpts, cacerts := CA} = certs("other.test"),
    {Server, Port} = server(v6, ?V6, 0, #{tls => TlsOpts}),
    try
        ?assertMatch({error, {tls_alert, {bad_certificate, _}}},
                     connect(<<"wss">>, <<"v6only.test">>, Port,
                             #{ssl_opts => [{cacerts, CA}]}))
    after
        ws_h1_tcp_server:stop(Server)
    end.

both_families_prefers_ipv6(_Config) ->
    {S6, S4, Port} = dual_server(),
    try
        {ok, Conn} = connect(<<"ws">>, <<"both.test">>, Port, #{}),
        ?assertEqual(v6, landed_on()),
        echo(Conn)
    after
        ws_h1_tcp_server:stop(S6),
        ws_h1_tcp_server:stop(S4)
    end.

both_families_falls_back_to_ipv4(_Config) ->
    %% Nothing listens on ::1 at this port: the IPv6 attempt is refused
    %% and the IPv4 address is tried next, within the timeout.
    {S4, Port} = server(v4, ?V4, 0, #{}),
    try
        {ok, Conn} = connect(<<"ws">>, <<"both.test">>, Port,
                             #{timeout => 2000}),
        ?assertEqual(v4, landed_on()),
        echo(Conn)
    after
        ws_h1_tcp_server:stop(S4)
    end.

name_that_does_not_resolve(_Config) ->
    ?assertEqual({error, nxdomain},
                 connect(<<"ws">>, <<"nowhere.test">>, 9, #{})).

tcp_opts_family_wins(_Config) ->
    %% A family in tcp_opts overrides the IPv6-first order.
    {S6, S4, Port} = dual_server(),
    try
        {ok, C4} = connect(<<"ws">>, <<"both.test">>, Port,
                           #{tcp_opts => [inet]}),
        ?assertEqual(v4, landed_on()),
        ok = ws:close(C4, 1000, <<>>),
        {ok, C6} = connect(<<"ws">>, <<"both.test">>, Port,
                           #{tcp_opts => [inet6]}),
        ?assertEqual(v6, landed_on()),
        ok = ws:close(C6, 1000, <<>>)
    after
        ws_h1_tcp_server:stop(S6),
        ws_h1_tcp_server:stop(S4)
    end.

tcp_opts_reach_the_socket(_Config) ->
    {S4, Port} = server(v4, ?V4, 0, #{}),
    try
        {ok, Conn} = connect(<<"ws">>, <<"127.0.0.1">>, Port,
                             #{tcp_opts => [{keepalive, true},
                                            {ip, ?V4}]}),
        Sock = session_socket(Conn),
        ?assertEqual({ok, [{keepalive, true}]},
                     inet:getopts(Sock, [keepalive])),
        ?assertMatch({ok, {?V4, _}}, inet:sockname(Sock)),
        echo(Conn)
    after
        ws_h1_tcp_server:stop(S4)
    end.

ssl_opts_inet6_still_works(_Config) ->
    %% The workaround callers used before 0.7: `inet6' in ssl_opts.
    #{server := TlsOpts, cacerts := CA} = certs("v6only.test"),
    {Server, Port} = server(v6, ?V6, 0, #{tls => TlsOpts}),
    try
        {ok, Conn} = connect(<<"wss">>, <<"v6only.test">>, Port,
                             #{ssl_opts => [inet6, {cacerts, CA}]}),
        ?assertEqual(v6, landed_on()),
        echo(Conn)
    after
        ws_h1_tcp_server:stop(Server)
    end.

ssl_opts_socket_options_still_apply(_Config) ->
    %% TCP options callers passed in ssl_opts reached the socket before
    %% tcp_opts existed; they still do.
    #{server := TlsOpts} = certs("v6only.test"),
    {S4, Port} = server(v4, ?V4, 0, #{tls => TlsOpts}),
    try
        {ok, Conn} = connect(<<"wss">>, <<"127.0.0.1">>, Port,
                             #{ssl_opts => [{verify, verify_none},
                                            {keepalive, true}]}),
        ?assertEqual({ok, [{keepalive, true}]},
                     ssl:getopts(session_socket(Conn), [keepalive])),
        echo(Conn)
    after
        ws_h1_tcp_server:stop(S4)
    end.

family_option_wins(_Config) ->
    {S6, S4, Port} = dual_server(),
    try
        {ok, C} = connect(<<"ws">>, <<"both.test">>, Port,
                          #{family => inet, tcp_opts => [inet6]}),
        ?assertEqual(v4, landed_on()),
        ok = ws:close(C, 1000, <<>>)
    after
        ws_h1_tcp_server:stop(S6),
        ws_h1_tcp_server:stop(S4)
    end.

happy_eyeballs_off_tries_in_turn(_Config) ->
    %% Without the race the addresses are tried one after the other:
    %% ::1 refuses, 127.0.0.1 answers.
    {S4, Port} = server(v4, ?V4, 0, #{}),
    try
        {ok, C} = connect(<<"ws">>, <<"both.test">>, Port,
                          #{happy_eyeballs => false, timeout => 2000}),
        ?assertEqual(v4, landed_on()),
        ok = ws:close(C, 1000, <<>>)
    after
        ws_h1_tcp_server:stop(S4)
    end.

%% ---------------------------------------------------------------------
%% Helpers

%% An echo server on `IP' whose handler reports to us as {Tag, Msg}.
server(Tag, IP, Port, Extra) ->
    Self = self(),
    Relay = spawn_link(fun() -> relay(Self, Tag) end),
    {ok, S} = ws_h1_tcp_server:start_link(maps:merge(
        #{ip => IP, port => Port, handler => ws_test_handler,
          handler_opts => #{mode => echo, notify => Relay}}, Extra)),
    {ok, P} = ws_h1_tcp_server:port(S),
    {S, P}.

%% Echo servers on ::1 and 127.0.0.1 with the same port. The port the
%% system picks for ::1 can be taken on 127.0.0.1; then pick again.
dual_server() ->
    dual_server(10).

dual_server(0) ->
    error(no_common_port);
dual_server(N) ->
    {S6, Port} = server(v6, ?V6, 0, #{}),
    try server(v4, ?V4, Port, #{}) of
        {S4, Port} -> {S6, S4, Port}
    catch
        error:{badmatch, {error, eaddrinuse}} ->
            ws_h1_tcp_server:stop(S6),
            dual_server(N - 1)
    end.

relay(Parent, Tag) ->
    receive {ws_test, Msg} -> Parent ! {Tag, Msg} end,
    relay(Parent, Tag).

%% Which server accepted the last connection.
landed_on() ->
    {Tag, _Req} = landed_on_req(),
    Tag.

landed_on_req() ->
    receive
        {Tag, {init, Req}} -> {Tag, Req}
    after 2000 -> error(no_server_reached)
    end.

connect(Scheme, Host, Port, Opts) ->
    Url = iolist_to_binary([Scheme, "://", Host, ":",
                            integer_to_list(Port), "/"]),
    ws:connect(Url, maps:merge(#{handler => client_forwarder_handler,
                                 handler_opts => #{notify => self()}},
                               Opts)).

echo(Conn) ->
    ok = ws:send(Conn, {text, <<"ping">>}),
    receive
        {ws_client_msg, {text, <<"ping">>}} -> ok
    after 2000 -> error(no_echo)
    end,
    ok = ws:close(Conn, 1000, <<>>).

header(Name, Hdrs) ->
    hd([V || {N, V} <- Hdrs, string:lowercase(N) =:= Name] ++ [undefined]).

%% The transport handle the client session owns.
session_socket(Pid) ->
    {_State, St} = sys:get_state(Pid),
    element(3, St).

%% A server certificate for `Name' and the CA certificates to trust it.
certs(Name) ->
    SAN = #'Extension'{extnID = ?'id-ce-subjectAltName',
                       extnValue = [{dNSName, Name}], critical = false},
    RSA = {key, {rsa, 2048, 65537}},
    #{server_config := S, client_config := C} = public_key:pkix_test_data(
        #{server_chain => #{root => [RSA], intermediates => [],
                            peer => [RSA, {extensions, [SAN]}]},
          client_chain => #{root => [RSA], intermediates => [],
                            peer => [RSA]}}),
    {cacerts, CA} = lists:keyfind(cacerts, 1, C),
    #{server => [{versions, ['tlsv1.3', 'tlsv1.2']} | S], cacerts => CA}.
