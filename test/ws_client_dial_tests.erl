%% @doc The address loop of `ws_client' with a fake connect function:
%% order of the attempts and the time budget, without a network.
-module(ws_client_dial_tests).
-include_lib("eunit/include/eunit.hrl").

-define(A6, {0,0,0,0,0,0,0,1}).
-define(B6, {0,0,0,0,0,0,0,2}).
-define(A4, {127,0,0,1}).
-define(B4, {127,0,0,2}).

ipv6_first_then_alternate_test() ->
    ?assertEqual([?A6, ?A4, ?B6, ?B4], ws_client:order_addrs([?A6, ?B6], [?A4, ?B4])),
    ?assertEqual([?A6, ?A4, ?B4], ws_client:order_addrs([?A6], [?A4, ?B4])),
    ?assertEqual([?A4], ws_client:order_addrs([], [?A4])).

stops_at_first_success_test() ->
    Self = self(),
    Connect = fun(Addr, _T) ->
        Self ! {tried, Addr},
        case Addr of ?A4 -> {ok, sock}; _ -> {error, econnrefused} end
    end,
    ?assertEqual({ok, sock},
                 ws_client:dial_addrs([?A6, ?A4, ?B6], Connect, 1000)),
    ?assertEqual([?A6, ?A4], tried()).

returns_last_error_test() ->
    Connect = fun(?A6, _) -> {error, econnrefused};
                 (?A4, _) -> {error, ehostunreach} end,
    ?assertEqual({error, ehostunreach},
                 ws_client:dial_addrs([?A6, ?A4], Connect, 1000)).

unreachable_addresses_share_the_timeout_test() ->
    %% Each attempt hangs for the time it is given: the total must stay
    %% within the caller's timeout, and both addresses get a turn.
    Self = self(),
    Connect = fun(Addr, T) ->
        Self ! {tried, Addr},
        timer:sleep(T),
        {error, timeout}
    end,
    T0 = erlang:monotonic_time(millisecond),
    ?assertEqual({error, timeout},
                 ws_client:dial_addrs([?A6, ?A4], Connect, 400)),
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    ?assert(Elapsed < 400 + 50),
    ?assertEqual([?A6, ?A4], tried()).

tried() ->
    receive {tried, A} -> [A | tried()] after 0 -> [] end.
