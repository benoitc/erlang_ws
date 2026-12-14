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

%% @doc How the client reaches a host over TCP: Happy Eyeballs (RFC 8305).
%%
%% `ws_client' calls `connect/5' for `ws://' and `wss://' alike (TLS
%% runs over the socket afterwards). An IP literal is connected to
%% directly. A host name is looked up for IPv6 and IPv4, and its
%% addresses are raced: they alternate, IPv6 first, a new attempt starts
%% every `connection_attempt_delay' ms or as soon as one fails, and the
%% first to connect wins. With `happy_eyeballs => false' they are tried
%% one after the other. The whole of it stays within the caller's
%% timeout.
%%
%% This module exists so that `ws_client' stays about URLs, TLS and the
%% HTTP upgrade. It is internal: `race/5', `sequential/3' and
%% `interleave/2' are exported for the unit tests.
-module(ws_happy).

-export([connect/5, default_attempt_delay/0]).
-export([race/5, sequential/3, interleave/2]).

%% RFC 8305 section 5 recommends 250 ms between connection attempts.
-define(DEFAULT_ATTEMPT_DELAY, 250).

-type opts() :: #{family => inet | inet6 | any,
                  happy_eyeballs => boolean(),
                  connection_attempt_delay => non_neg_integer()}.
-type connect_fun() :: fun((inet:ip_address(), timeout()) ->
                               {ok, term()} | {error, term()}).
-type handoff_fun() :: fun((term(), pid()) -> ok | {error, term()}).
-export_type([opts/0]).

%% An IP literal (v4 or v6) is connected to as is. A name is resolved
%% for both families; its addresses are raced (Happy Eyeballs), or tried
%% one after the other with `happy_eyeballs => false'.
-spec connect(binary() | string(), inet:port_number(),
              [gen_tcp:connect_option()], opts(), timeout()) ->
    {ok, gen_tcp:socket()} | {error, term()}.
connect(Host, Port, SockOpts0, Opts, Timeout) when is_binary(Host) ->
    connect(binary_to_list(Host), Port, SockOpts0, Opts, Timeout);
connect(HostStr, Port, SockOpts0, Opts, Timeout) ->
    %% Every address reaches gen_tcp as a tuple, which sets the family;
    %% `inet' / `inet6' only choose what to resolve.
    SockOpts = [O || O <- SockOpts0, O =/= inet, O =/= inet6],
    case inet:parse_address(HostStr) of
        {ok, Addr} ->
            gen_tcp:connect(Addr, Port, SockOpts, Timeout);
        {error, _} ->
            Start = erlang:monotonic_time(millisecond),
            case resolve(HostStr, maps:get(family, Opts, any), Timeout) of
                {ok, Addrs} ->
                    Connect = fun(A, T) ->
                                  gen_tcp:connect(A, Port, SockOpts, T)
                              end,
                    Left = remaining(Timeout, Start),
                    case maps:get(happy_eyeballs, Opts, true) of
                        true ->
                            race(Addrs, Connect,
                                 fun gen_tcp:controlling_process/2,
                                 attempt_delay(Opts), Left);
                        false ->
                            sequential(Addrs, Connect, Left)
                    end;
                {error, _} = E ->
                    E
            end
    end.

attempt_delay(Opts) ->
    maps:get(connection_attempt_delay, Opts, ?DEFAULT_ATTEMPT_DELAY).

%% @doc The delay RFC 8305 section 5 recommends between two attempts.
-spec default_attempt_delay() -> non_neg_integer().
default_attempt_delay() -> ?DEFAULT_ATTEMPT_DELAY.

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
    case {interleave(V6, V4), remaining(Timeout, Start)} of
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

%% @doc RFC 8305 section 4 order: the families alternate, IPv6 first.
-spec interleave([inet:ip_address()], [inet:ip_address()]) ->
    [inet:ip_address()].
interleave([], V4) -> V4;
interleave(V6, []) -> V6;
interleave([A6 | V6], [A4 | V4]) -> [A6, A4 | interleave(V6, V4)].

%% --- Happy Eyeballs (RFC 8305 section 5) ------------------------------
%%
%% Start a connect to the first address; every `Delay' ms, or as soon as
%% an attempt fails, start the next one, while the earlier ones keep
%% going. The first to connect wins. Each attempt runs in its own
%% process and keeps its socket until the caller takes it, so the losers
%% are killed and their sockets close with them: nothing is left open
%% and nothing reaches the caller but the winner. The whole race stays
%% within `Timeout'. When every address fails, the last error is
%% returned. The same scheme as `quic_happy' in erlang_quic.

%% @doc Race `Addrs' with `Connect(Addr, Timeout)', a new attempt every
%% `Delay' ms; `Handoff(Sock, Pid)' gives the winner's socket to the
%% caller.
-spec race([inet:ip_address()], connect_fun(), handoff_fun(),
           non_neg_integer(), timeout()) -> {ok, term()} | {error, term()}.
race([Addr], Connect, _Handoff, _Delay, Timeout) ->
    Connect(Addr, Timeout);
race(Addrs, Connect, Handoff, Delay, Timeout) ->
    St0 = #{ref => make_ref(), connect => Connect, handoff => Handoff,
            delay => Delay, start => erlang:monotonic_time(millisecond),
            timeout => Timeout, pending => Addrs, attempts => #{},
            timer => undefined, last => {error, timeout}},
    {Result, St} = race_loop(start_next(St0)),
    race_cleanup(St),
    Result.

race_loop(#{pending := [], attempts := Attempts, last := Last} = St)
        when map_size(Attempts) =:= 0 ->
    {Last, St};
race_loop(#{ref := Ref, attempts := Attempts, timer := TRef} = St) ->
    receive
        {Ref, Pid, connected} when is_map_key(Pid, Attempts) ->
            case take(Pid, St) of
                {ok, _} = Ok -> {Ok, drop(Pid, St)};
                {error, _} = E -> race_loop(start_next(drop(Pid, St#{last := E})))
            end;
        {Ref, Pid, {error, _} = E} when is_map_key(Pid, Attempts) ->
            race_loop(start_next(drop(Pid, St#{last := E})));
        {'DOWN', _, process, Pid, Reason} when is_map_key(Pid, Attempts) ->
            race_loop(start_next(drop(Pid, St#{last := {error, Reason}})));
        {timeout, TRef, next_attempt} ->
            race_loop(start_next(St#{timer := undefined}))
    after left(St) ->
        {{error, timeout}, St}
    end.

%% Start the next address, and arm the delay for the one after it.
start_next(#{pending := []} = St) ->
    St;
start_next(#{pending := [Addr | Rest], ref := Ref, connect := Connect,
             attempts := Attempts, delay := Delay} = St) ->
    cancel_timer(St),
    Caller = self(),
    T = left(St),
    {Pid, MRef} = spawn_monitor(fun() -> attempt(Caller, Ref, Connect, Addr, T) end),
    TRef = case Rest of
        [] -> undefined;
        _ -> erlang:start_timer(Delay, self(), next_attempt)
    end,
    St#{pending := Rest, attempts := Attempts#{Pid => MRef}, timer := TRef}.

%% One connect. On success, wait for the caller to take the socket; if
%% the caller goes away or kills us instead, the socket closes with us.
attempt(Caller, Ref, Connect, Addr, Timeout) ->
    CMRef = erlang:monitor(process, Caller),
    case Connect(Addr, Timeout) of
        {ok, Sock} ->
            Caller ! {Ref, self(), connected},
            receive
                {Ref, take, Handoff} ->
                    case Handoff(Sock, Caller) of
                        ok -> Caller ! {Ref, self(), {taken, Sock}};
                        {error, _} = E -> Caller ! {Ref, self(), {taken, E}}
                    end;
                {'DOWN', CMRef, process, Caller, _} ->
                    ok
            end;
        {error, _} = E ->
            Caller ! {Ref, self(), E}
    end.

take(Pid, #{ref := Ref, handoff := Handoff}) ->
    Pid ! {Ref, take, Handoff},
    receive
        {Ref, Pid, {taken, {error, _} = E}} -> E;
        {Ref, Pid, {taken, Sock}} -> {ok, Sock};
        {'DOWN', _, process, Pid, Reason} -> {error, Reason}
    end.

drop(Pid, #{attempts := Attempts} = St) ->
    {MRef, Rest} = maps:take(Pid, Attempts),
    erlang:demonitor(MRef, [flush]),
    St#{attempts := Rest}.

%% Kill what is still running (their sockets close with them) and leave
%% nothing of the race in the mailbox.
race_cleanup(#{ref := Ref, attempts := Attempts} = St) ->
    cancel_timer(St),
    maps:foreach(fun(Pid, MRef) ->
                     exit(Pid, kill),
                     erlang:demonitor(MRef, [flush])
                 end, Attempts),
    flush(Ref).

flush(Ref) ->
    receive {Ref, _, _} -> flush(Ref) after 0 -> ok end.

cancel_timer(#{timer := undefined}) ->
    ok;
cancel_timer(#{timer := TRef}) ->
    _ = erlang:cancel_timer(TRef),
    receive {timeout, TRef, next_attempt} -> ok after 0 -> ok end.

left(#{timeout := Timeout, start := Start}) ->
    remaining(Timeout, Start).

%% --- One address after the other (happy_eyeballs => false) -----------
%%
%% Each attempt gets an equal share of the time left, so one
%% unreachable address cannot use up the time of the others.
%% @doc Try `Addrs' one after the other within `Timeout'.
-spec sequential([inet:ip_address()], connect_fun(), timeout()) ->
    {ok, term()} | {error, term()}.
sequential(Addrs, Connect, Timeout) ->
    sequential(Addrs, Connect, Timeout,
               erlang:monotonic_time(millisecond), {error, timeout}).

sequential([], _Connect, _Timeout, _Start, LastErr) ->
    LastErr;
sequential([Addr | Rest] = Addrs, Connect, Timeout, Start, LastErr) ->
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
    sequential(Rest, Connect, Timeout, Start, Err).

remaining(infinity, _) -> infinity;
remaining(Timeout, Start) ->
    Elapsed = erlang:monotonic_time(millisecond) - Start,
    max(0, Timeout - Elapsed).
