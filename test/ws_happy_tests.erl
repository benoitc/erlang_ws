%% @doc `ws_happy' with a fake connect function,
%% without a network: the order of the addresses, the Happy Eyeballs
%% race (`race/5'), and the one-after-the-other loop used with
%% `happy_eyeballs => false' (`sequential/3').
-module(ws_happy_tests).
-include_lib("eunit/include/eunit.hrl").

-define(A6, {0,0,0,0,0,0,0,1}).
-define(B6, {0,0,0,0,0,0,0,2}).
-define(A4, {127,0,0,1}).
-define(B4, {127,0,0,2}).

ipv6_first_then_alternate_test() ->
    ?assertEqual([?A6, ?A4, ?B6, ?B4], ws_happy:interleave([?A6, ?B6], [?A4, ?B4])),
    ?assertEqual([?A6, ?A4, ?B4], ws_happy:interleave([?A6], [?A4, ?B4])),
    ?assertEqual([?A4], ws_happy:interleave([], [?A4])).

stops_at_first_success_test() ->
    Self = self(),
    Connect = fun(Addr, _T) ->
        Self ! {tried, Addr},
        case Addr of ?A4 -> {ok, sock}; _ -> {error, econnrefused} end
    end,
    ?assertEqual({ok, sock},
                 ws_happy:sequential([?A6, ?A4, ?B6], Connect, 1000)),
    ?assertEqual([?A6, ?A4], tried()).

returns_last_error_test() ->
    Connect = fun(?A6, _) -> {error, econnrefused};
                 (?A4, _) -> {error, ehostunreach} end,
    ?assertEqual({error, ehostunreach},
                 ws_happy:sequential([?A6, ?A4], Connect, 1000)).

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
                 ws_happy:sequential([?A6, ?A4], Connect, 400)),
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    ?assert(Elapsed < 400 + 50),
    ?assertEqual([?A6, ?A4], tried()).

tried() ->
    receive {tried, A} -> [A | tried()] after 0 -> [] end.

%% ---------------------------------------------------------------------
%% Happy Eyeballs race

-define(KEEP, fun(_Sock, _NewOwner) -> ok end).

%% A fake connect: reports when each attempt starts and the "socket" it
%% opens (a process linked to the attempt, so it dies with it), then
%% behaves as `Plan' says for that address.
fake(Plan) ->
    flush_mailbox(),
    Test = self(),
    T0 = erlang:monotonic_time(millisecond),
    fun(Addr, _T) ->
        Test ! {started, Addr, erlang:monotonic_time(millisecond) - T0, self()},
        case maps:get(Addr, Plan) of
            {ok_after, Ms} ->
                timer:sleep(Ms),
                Sock = spawn_link(fun() -> receive after infinity -> ok end end),
                Test ! {sock, Addr, Sock},
                {ok, Sock};
            {error_after, Ms, R} ->
                timer:sleep(Ms),
                {error, R};
            hang ->
                timer:sleep(infinity)
        end
    end.

flush_mailbox() ->
    receive _ -> flush_mailbox() after 0 -> ok end.

started() ->
    receive {started, A, At, Pid} -> [{A, At, Pid} | started()]
    after 0 -> []
    end.

socks() ->
    receive {sock, A, S} -> [{A, S} | socks()] after 0 -> [] end.

race_first_to_connect_wins_test() ->
    %% ::1 hangs; 127.0.0.1 starts after the delay and connects.
    Connect = fake(#{?A6 => hang, ?A4 => {ok_after, 0}}),
    T0 = erlang:monotonic_time(millisecond),
    {ok, Sock} = ws_happy:race([?A6, ?A4], Connect, ?KEEP, 100, 2000),
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    ?assert(Elapsed >= 100 andalso Elapsed < 600),
    ?assertEqual([{?A4, Sock}], socks()),
    ?assert(is_process_alive(Sock)),
    %% The hanging attempt is gone.
    [{?A6, _, P6}, {?A4, At4, _}] = started(),
    ?assertNot(is_process_alive(P6)),
    ?assert(At4 >= 100).

race_failure_starts_the_next_at_once_test() ->
    Connect = fake(#{?A6 => {error_after, 0, econnrefused},
                     ?A4 => {ok_after, 0}}),
    {ok, _} = ws_happy:race([?A6, ?A4], Connect, ?KEEP, 1000, 2000),
    [{?A6, _, _}, {?A4, At4, _}] = started(),
    ?assert(At4 < 500).

race_losers_are_closed_test() ->
    %% Both connect; only the winner's socket is left open.
    Connect = fake(#{?A6 => {ok_after, 0}, ?A4 => {ok_after, 0}}),
    {ok, Win} = ws_happy:race([?A6, ?A4], Connect, ?KEEP, 0, 2000),
    timer:sleep(50),
    Socks = socks(),
    ?assert(lists:keymember(Win, 2, Socks)),
    [?assertEqual(S =:= Win, is_process_alive(S)) || {_, S} <- Socks],
    [?assertNot(is_process_alive(P)) || {_, _, P} <- started()].

race_returns_last_error_test() ->
    Connect = fake(#{?A6 => {error_after, 0, econnrefused},
                     ?A4 => {error_after, 20, ehostunreach}}),
    ?assertEqual({error, ehostunreach},
                 ws_happy:race([?A6, ?A4], Connect, ?KEEP, 100, 2000)).

race_stays_within_the_timeout_test() ->
    Connect = fake(#{?A6 => hang, ?A4 => hang, ?B6 => hang}),
    T0 = erlang:monotonic_time(millisecond),
    ?assertEqual({error, timeout},
                 ws_happy:race([?A6, ?A4, ?B6], Connect, ?KEEP,
                                      100, 300)),
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    ?assert(Elapsed < 300 + 50),
    Started = started(),
    ?assertEqual([?A6, ?A4, ?B6], [A || {A, _, _} <- Started]),
    [?assertNot(is_process_alive(P)) || {_, _, P} <- Started],
    %% Nothing from the race is left in the mailbox.
    receive Any -> ?assertEqual(nothing, Any) after 50 -> ok end.

race_single_address_connects_directly_test() ->
    Self = self(),
    Connect = fun(?A4, _) -> {ok, self()} end,
    ?assertEqual({ok, Self},
                 ws_happy:race([?A4], Connect, ?KEEP, 100, 1000)).
