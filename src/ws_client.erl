%% Copyright 2026 Benoit Chesneau
%%
%% Licensed under the Apache License, Version 2.0 (the "License");
%% you may not use this file except in compliance with the License.
%% You may obtain a copy of the License at
%%
%%     http://www.apache.org/licenses/LICENSE-2.0
%%
%% Unless required by applicable law or agreed to in writing, software
%% distributed under the License is distributed on an "AS IS" BASIS,
%% WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
%% See the License for the specific language governing permissions and
%% limitations under the License.

%% @doc WebSocket client connect for `ws://' / `wss://' URLs.
%%
%% The client connects over plain TCP (`ws') or TLS (`wss'), sends the
%% HTTP/1.1 upgrade request, validates the 101 response, and starts a
%% `ws_session' running in client mode.
%%
%% HTTP/2 and HTTP/3 client flows piggy-back on an already-established
%% H2/H3 connection owned by the embedder; they are driven through
%% `ws_h2_upgrade' / `ws_h3_upgrade' plus a transport adapter the
%% embedder supplies, not through this module.
-module(ws_client).

-export([connect/2]).

-ifdef(TEST).
-export([dial_addrs/3, order_addrs/2]).
-endif.

-type url() :: binary() | string().
-type opts() :: #{
    handler            := module(),
    handler_opts       => term(),
    subprotocols       => [binary()],
    extensions         => [binary()],
    %% Offer permessage-deflate (RFC 7692); when the server agrees the
    %% session runs compressed in both directions.
    compress           => boolean(),
    origin             => binary(),
    extra_headers      => [{binary(), binary()}],
    timeout            => timeout(),
    max_handshake_size => pos_integer(),
    ssl_opts           => list(),
    %% Options for the TCP socket, for ws:// and wss:// alike: a family
    %% (`inet' or `inet6', which wins over the IPv6-first order), a
    %% source address `{ip, Addr}', keepalive, ...
    tcp_opts           => [gen_tcp:connect_option()],
    parser_opts        => map(),
    idle_timeout       => timeout(),
    close_timeout      => timeout()
}.

%% Default guard against a peer that feeds us bytes but never
%% completes the 101 response — stop accumulating at 64 KiB.
-define(DEFAULT_MAX_HANDSHAKE, 64 * 1024).

-export_type([url/0, opts/0]).

-spec connect(url(), opts()) -> {ok, pid()} | {error, term()}.
connect(Url, Opts) ->
    case parse_url(Url) of
        {ok, Scheme, Host, Port, Path} ->
            Timeout = maps:get(timeout, Opts, 15000),
            MaxHs = maps:get(max_handshake_size, Opts, ?DEFAULT_MAX_HANDSHAKE),
            case dial(Scheme, Host, Port, Opts, Timeout) of
                {ok, Transport, Handle} ->
                    upgrade(Transport, Handle, Host, Port, Path, Opts,
                            Timeout, MaxHs);
                {error, _} = E ->
                    E
            end;
        {error, _} = E -> E
    end.

%% ---------------------------------------------------------------------
%% URL parsing

parse_url(Url) when is_list(Url) ->
    parse_url(list_to_binary(Url));
parse_url(<<"ws://", Rest/binary>>) ->
    parse_rest(ws, Rest, 80);
parse_url(<<"wss://", Rest/binary>>) ->
    parse_rest(wss, Rest, 443);
parse_url(_) ->
    {error, invalid_scheme}.

parse_rest(Scheme, Rest, DefaultPort) ->
    {HostPort, Path} =
        case binary:split(Rest, <<"/">>) of
            [HP] -> {HP, <<"/">>};
            [HP, Rem] -> {HP, <<"/", Rem/binary>>}
        end,
    case split_host_port(HostPort, DefaultPort) of
        {ok, Host, Port} -> {ok, Scheme, Host, Port, Path};
        {error, _} = E   -> E
    end.

%% Split the authority into host + port. Supports IPv6 literals in
%% brackets (`[::1]', `[::1]:8080') and returns the bare host (no
%% brackets) for the connect call. A non-numeric port is a typed error
%% rather than a crash.
split_host_port(<<"[", Rest/binary>>, DefaultPort) ->
    case binary:split(Rest, <<"]">>) of
        [Addr, <<>>]              -> {ok, Addr, DefaultPort};
        [Addr, <<":", P/binary>>] -> with_port(Addr, P);
        _                         -> {error, invalid_url}
    end;
split_host_port(HostPort, DefaultPort) ->
    case binary:split(HostPort, <<":">>) of
        [H]    -> {ok, H, DefaultPort};
        [H, P] -> with_port(H, P);
        _      -> {error, invalid_url}
    end.

with_port(Host, PortBin) ->
    try binary_to_integer(PortBin) of
        Port when Port >= 0, Port =< 65535 -> {ok, Host, Port};
        _ -> {error, {invalid_port, PortBin}}
    catch
        _:_ -> {error, {invalid_port, PortBin}}
    end.

%% ---------------------------------------------------------------------
%% Dial + upgrade

dial(ws, Host, Port, Opts, Timeout) ->
    case connect_tcp(Host, Port, tcp_opts(Opts), family(Opts), Timeout) of
        {ok, Sock} -> {ok, ws_transport_gen_tcp, Sock};
        Err -> Err
    end;
dial(wss, Host, Port, Opts, Timeout) ->
    %% TCP first, then TLS over that socket: the address loop and
    %% tcp_opts apply as for ws://, and the certificate is checked
    %% against the name in the URL (server_name_indication), not
    %% against whichever address answered.
    Start = erlang:monotonic_time(millisecond),
    BaseOpts = [binary, {active, false},
                {verify, verify_peer},
                {cacerts, public_key:cacerts_get()},
                {server_name_indication, binary_to_list(Host)}],
    {SockFromSsl, UserSsl} = lists:partition(fun socket_option/1,
                                             maps:get(ssl_opts, Opts, [])),
    SslOpts = merge_ssl_opts(BaseOpts, UserSsl),
    TcpOpts = tcp_opts(Opts#{tcp_opts => SockFromSsl ++
                                         maps:get(tcp_opts, Opts, [])}),
    case connect_tcp(Host, Port, TcpOpts, family(Opts), Timeout) of
        {ok, Tcp} ->
            case ssl:connect(Tcp, SslOpts, remaining(Timeout, Start)) of
                {ok, Sock} -> {ok, ws_transport_ssl, Sock};
                Err ->
                    _ = gen_tcp:close(Tcp),
                    Err
            end;
        Err -> Err
    end.

tcp_opts(Opts) ->
    [binary, {active, false}, {packet, 0} | maps:get(tcp_opts, Opts, [])].

%% The address family the caller asked for, if any: `inet' or `inet6'
%% in tcp_opts, or implied by a source address `{ip, Addr}'. `inet6' in
%% ssl_opts, the workaround before tcp_opts existed, still counts.
family(Opts) ->
    Hints = [F || O <- maps:get(ssl_opts, Opts, []) ++
                       maps:get(tcp_opts, Opts, []),
                  F <- [family_hint(O)], F =/= none],
    case Hints of
        [] -> any;
        _ -> lists:last(Hints)
    end.

family_hint(inet) -> inet;
family_hint(inet6) -> inet6;
family_hint({ip, Addr}) when tuple_size(Addr) =:= 4 -> inet;
family_hint({ip, Addr}) when tuple_size(Addr) =:= 8 -> inet6;
family_hint(_) -> none.

%% Options of the TCP socket itself. Before tcp_opts existed callers
%% passed them in ssl_opts, and ssl:connect/4 applied them when it
%% opened the socket. ssl:connect/3 on an open socket ignores them, so
%% they move to the TCP connect. Options TLS handles itself (mode,
%% active, packet, ...) stay in ssl_opts.
socket_option(inet) -> true;
socket_option(inet6) -> true;
socket_option({Key, _}) ->
    lists:member(Key, [ip, port, ifaddr, fd, local, netns, bind_to_device,
                       tcp_module, inet_backend, keepalive, nodelay,
                       linger, recbuf, sndbuf, buffer, priority, tos,
                       tclass, ttl, reuseaddr, reuseport, delay_send,
                       dontroute, send_timeout, send_timeout_close,
                       high_watermark, low_watermark, show_econnreset,
                       exit_on_close, ipv6_v6only]);
socket_option(_) -> false.

%% An IP literal (v4 or v6) is connected to as is. A name is resolved
%% for both families and its addresses tried in turn, IPv6 first.
connect_tcp(Host, Port, SockOpts, Family, Timeout) ->
    HostStr = binary_to_list(Host),
    case inet:parse_address(HostStr) of
        {ok, Addr} ->
            gen_tcp:connect(Addr, Port, SockOpts, Timeout);
        {error, _} ->
            Start = erlang:monotonic_time(millisecond),
            case resolve(HostStr, Family, Timeout) of
                {ok, Addrs} ->
                    dial_addrs(Addrs,
                               fun(A, T) ->
                                   gen_tcp:connect(A, Port, SockOpts, T)
                               end,
                               remaining(Timeout, Start));
                {error, _} = E ->
                    E
            end
    end.

%% Addresses of `Name', IPv6 and IPv4 alternating, IPv6 first (RFC 8305
%% section 4). An error only when no family resolves. The lookups count
%% against the caller's timeout like the connects.
resolve(Name, Family, Timeout) ->
    Start = erlang:monotonic_time(millisecond),
    V6 = case Family of
        inet -> [];
        _ -> [A || A <- getaddrs(Name, inet6, Timeout), not v4_mapped(A)]
    end,
    V4 = case Family of
        inet6 -> [];
        _ -> getaddrs(Name, inet, remaining(Timeout, Start))
    end,
    case {order_addrs(V6, V4), remaining(Timeout, Start)} of
        {[], 0} -> {error, timeout};
        {[], _} -> {error, nxdomain};
        {Addrs, _} -> {ok, Addrs}
    end.

getaddrs(Name, Family, Timeout) ->
    case inet:getaddrs(Name, Family, Timeout) of
        {ok, Addrs} -> Addrs;
        {error, _} -> []
    end.

%% Some resolvers answer an inet6 query for an IPv4-only name with
%% ::ffff:a.b.c.d; the IPv4 list already has those.
v4_mapped({0, 0, 0, 0, 0, 16#ffff, _, _}) -> true;
v4_mapped(_) -> false.

order_addrs([], V4) -> V4;
order_addrs(V6, []) -> V6;
order_addrs([A6 | V6], [A4 | V4]) -> [A6, A4 | order_addrs(V6, V4)].

%% Try each address in turn and stop at the first that connects. The
%% whole loop stays within `Timeout': each attempt gets an equal share
%% of what is left, so one unreachable address cannot use up the time
%% of the others. Returns the last error when none connects.
dial_addrs(Addrs, Connect, Timeout) ->
    dial_addrs(Addrs, Connect, Timeout,
               erlang:monotonic_time(millisecond), {error, timeout}).

dial_addrs([], _Connect, _Timeout, _Start, LastErr) ->
    LastErr;
dial_addrs([Addr | Rest] = Addrs, Connect, Timeout, Start, LastErr) ->
    case remaining(Timeout, Start) of
        0 ->
            LastErr;
        infinity ->
            next_addr(Connect(Addr, infinity), Rest, Connect, Timeout, Start);
        Left ->
            Share = max(1, Left div length(Addrs)),
            next_addr(Connect(Addr, Share), Rest, Connect, Timeout, Start)
    end.

next_addr({ok, _} = Ok, _Rest, _Connect, _Timeout, _Start) ->
    Ok;
next_addr({error, _} = Err, Rest, Connect, Timeout, Start) ->
    dial_addrs(Rest, Connect, Timeout, Start, Err).

merge_ssl_opts(Base, User) ->
    %% Let the user override any base option.
    UserKeys = [element(1, T) || T <- User, is_tuple(T)],
    Filtered = [B || B <- Base,
                     not is_tuple(B) orelse
                     not lists:member(element(1, B), UserKeys)],
    Filtered ++ User.

upgrade(Transport, Handle, Host, Port, Path, Opts, Timeout, MaxHs) ->
    ClientOpts0 = maps:with([subprotocols, extensions, origin, extra_headers], Opts),
    ClientOpts = case maps:get(compress, Opts, false) of
        true ->
            Offer = iolist_to_binary(ws_deflate:client_offer(#{})),
            Exts = maps:get(extensions, ClientOpts0, []),
            ClientOpts0#{extensions => Exts ++ [Offer]};
        false ->
            ClientOpts0
    end,
    {Key, Hdrs} = ws_h1_upgrade:build_request(Host, Port, Path, ClientOpts),
    Request = format_request(Path, Hdrs),
    case Transport:send(Handle, Request) of
        ok ->
            case read_response(Transport, Handle, Timeout, MaxHs) of
                {ok, Status, RespHdrs, Rest} ->
                    case ws_h1_upgrade:validate_response(Status, RespHdrs) of
                        {ok, Info} ->
                            %% `Rest' is any bytes that followed the 101 in
                            %% the same recv — a server that greets the
                            %% instant the upgrade completes coalesces its
                            %% first frame there. It must reach the session,
                            %% not be dropped, or the connection goes silent.
                            verify_accept(Key, Info, Transport, Handle, Rest,
                                          Opts);
                        Err ->
                            _ = Transport:close(Handle),
                            Err
                    end;
                Err ->
                    _ = Transport:close(Handle),
                    Err
            end;
        Err ->
            _ = Transport:close(Handle),
            Err
    end.

verify_accept(Key, Info, Transport, Handle, Rest, Opts) ->
    Expected = ws_h1_upgrade:accept_key(Key),
    case maps:get(accept, Info) of
        Expected ->
            start_session(Transport, Handle, Info, Rest, Opts);
        _ ->
            _ = Transport:close(Handle),
            {error, sec_websocket_accept_mismatch}
    end.

start_session(Transport, Handle, Info, Rest, Opts) ->
    case deflate_from_response(Info, Opts) of
        {error, _} = DErr ->
            _ = Transport:close(Handle),
            DErr;
        Deflate ->
            start_session(Transport, Handle, Info, Rest, Opts, Deflate)
    end.

start_session(Transport, Handle, Info, Rest, Opts, Deflate) ->
    HandlerMod = maps:get(handler, Opts),
    HandlerOpts = maps:get(handler_opts, Opts, #{}),
    ParserOpts = maps:get(parser_opts, Opts, #{}),
    Req = #{response => Info},
    StartOpts0 = maps:merge(
        maps:with([idle_timeout, close_timeout], Opts),
        #{
            transport    => Transport,
            handle       => Handle,
            role         => client,
            handler      => HandlerMod,
            handler_opts => HandlerOpts,
            req          => Req,
            parser_opts  => ParserOpts,
            %% Bytes read past the 101 in the handshake recv — replayed by
            %% the session before it reads more from the socket.
            initial_data => Rest
        }),
    StartOpts = case Deflate of
        undefined -> StartOpts0;
        {ok, Negotiated} -> StartOpts0#{deflate => Negotiated}
    end,
    case ws_session:start_link(StartOpts) of
        {ok, Pid} ->
            case Transport:controlling_process(Handle, Pid) of
                ok ->
                    ok = ws_session:activate(Pid),
                    {ok, Pid};
                Err ->
                    ws_session:stop(Pid),
                    Err
            end;
        Err -> Err
    end.

%% When permessage-deflate was offered, look for the server's
%% acceptance in the 101 response extensions. A malformed acceptance is
%% an error; an absent one simply runs the session uncompressed.
deflate_from_response(Info, Opts) ->
    case maps:get(compress, Opts, false) of
        false -> undefined;
        true -> find_deflate_response(maps:get(extensions, Info, []))
    end.

find_deflate_response([]) ->
    undefined;
find_deflate_response([Ext | Rest]) ->
    case ws_deflate:parse_offer(Ext) of
        {ok, Params} ->
            case ws_deflate:parse_server_response(Params) of
                {ok, _} = Ok -> Ok;
                {error, _} = E -> E
            end;
        not_deflate ->
            find_deflate_response(Rest)
    end.

%% ---------------------------------------------------------------------
%% Minimal HTTP/1.1 response reader: we only need status line and
%% headers until the blank-line boundary, then hand the remainder back
%% to the session. The handshake response cannot carry a body.

format_request(Path, Hdrs) ->
    [<<"GET ">>, Path, <<" HTTP/1.1\r\n">>,
     [[N, <<": ">>, V, <<"\r\n">>] || {N, V} <- Hdrs],
     <<"\r\n">>].

read_response(Transport, Handle, Timeout, MaxHs) ->
    Start = erlang:monotonic_time(millisecond),
    read_response_loop(Transport, Handle, <<>>, Timeout, Start, MaxHs).

read_response_loop(Transport, Handle, Acc, Timeout, Start, MaxHs) ->
    case erlang:decode_packet(http_bin, Acc, []) of
        {more, _} ->
            case grow(Transport, Handle, Acc, Timeout, Start, MaxHs) of
                {ok, Acc2} ->
                    read_response_loop(Transport, Handle, Acc2,
                                       Timeout, Start, MaxHs);
                Err -> Err
            end;
        {ok, {http_response, _Ver, Status, _Reason}, Rest} ->
            read_headers(Transport, Handle, Rest, Status, [],
                         Timeout, Start, MaxHs);
        {ok, {http_error, _}, _} ->
            {error, bad_http_response};
        {error, R} ->
            {error, R}
    end.

read_headers(Transport, Handle, Buf, Status, Acc, Timeout, Start, MaxHs) ->
    case erlang:decode_packet(httph_bin, Buf, []) of
        {more, _} ->
            case grow(Transport, Handle, Buf, Timeout, Start, MaxHs) of
                {ok, Buf2} ->
                    read_headers(Transport, Handle, Buf2,
                                 Status, Acc, Timeout, Start, MaxHs);
                Err -> Err
            end;
        {ok, http_eoh, Rest} ->
            {ok, Status, lists:reverse(Acc), Rest};
        {ok, {http_header, _, Name, _, Value}, Rest} ->
            Name2 = normalize_header_name(Name),
            read_headers(Transport, Handle, Rest, Status,
                         [{Name2, Value} | Acc], Timeout, Start, MaxHs);
        {error, R} ->
            {error, R}
    end.

grow(Transport, Handle, Acc, Timeout, Start, MaxHs) ->
    case do_recv(Transport, Handle, remaining(Timeout, Start)) of
        {ok, Bin} ->
            Acc2 = <<Acc/binary, Bin/binary>>,
            case byte_size(Acc2) > MaxHs of
                true  -> {error, handshake_response_too_big};
                false -> {ok, Acc2}
            end;
        Err -> Err
    end.

normalize_header_name(Name) when is_atom(Name) ->
    string:lowercase(atom_to_binary(Name, utf8));
normalize_header_name(Name) when is_binary(Name) ->
    string:lowercase(Name).

do_recv(Mod, Handle, Timeout) ->
    case erlang:function_exported(Mod, recv, 2) of
        true  -> Mod:recv(Handle, Timeout);
        false -> {error, {transport_does_not_support_recv, Mod}}
    end.

remaining(infinity, _) -> infinity;
remaining(Timeout, Start) ->
    Elapsed = erlang:monotonic_time(millisecond) - Start,
    max(0, Timeout - Elapsed).
