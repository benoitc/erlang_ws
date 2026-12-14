# Guide

A walk-through of `erlang_ws` from handler to shipping server.

- [Before you start](#before-you-start)
- [A minimal handler](#a-minimal-handler)
- [Running a server](#running-a-server)
- [Running a client](#running-a-client)
- [Sending frames from the outside](#sending-frames-from-the-outside)
- [Closing the connection](#closing-the-connection)
- [Subprotocols and extensions](#subprotocols-and-extensions)
- [TLS (`wss://`)](#tls-wss)
- [Limits and timeouts](#limits-and-timeouts)
- [Bringing your own HTTP layer](#bringing-your-own-http-layer)

Every snippet in this guide is mechanically exercised by
`test/ws_docs_snippets_SUITE.erl`. If you copy one out and it fails
for you, that is a bug in the library or the documentation.

## Before you start

You write a handler module; the library runs one session process per
connection and calls your handler from it. If the words handler,
session, transport or embedder are new to you, read
[concepts](concepts.md) first: it is short.

## A minimal handler

```erlang
-module(greet_handler).
-behaviour(ws_handler).

-export([init/2, handle_in/2, handle_info/2, terminate/2]).

%% ---- required callbacks ---------------------------------------------

%% Called once, right after the peer's upgrade has been accepted and
%% before any inbound frame is dispatched. `Req` is whatever the
%% embedder supplied to `ws:accept/5` (method, path, headers, ...).
%% `Opts` is `HandlerOpts` from the same call.
init(_Req, Opts) ->
    {ok, Opts}.

%% Called for every complete message decoded from the peer. Return:
%%   {ok,     State}           — do nothing else
%%   {reply,  Frame | [Frame], State}  — send one or more frames
%%   {stop,   Reason,          State}  — terminate the session
handle_in({text, Data}, State) ->
    Reply = <<"hello ", Data/binary>>,
    {reply, {text, Reply}, State};
handle_in({binary, _}, State) ->
    {ok, State};
handle_in({ping, _}, State) ->
    %% The session already answered with a pong before calling us;
    %% this callback exists only so we can audit pings if we want to.
    {ok, State};
handle_in({pong, _}, State) ->
    {ok, State};
handle_in(close, State) ->
    {ok, State};
handle_in({close, _Code, _Reason}, State) ->
    {ok, State}.

%% Any Erlang message that arrives while the session is alive and is
%% not a transport event ends up here. Return a `{reply, ...}` to turn
%% a message into a WebSocket frame.
handle_info(_Msg, State) ->
    {ok, State}.

%% Called exactly once on session shutdown.
terminate(_Reason, _State) ->
    ok.
```

Every return shape that's legal for `handle_in/2` is also legal for
`init/2` and `handle_info/2`. A `{stop, Reason, State}` from `init/2`
refuses the connection: the session does not start and `terminate/2`
is called with that state.

## Running a server

The bundled reference HTTP/1.1 listener is the fastest way to get a
handler in front of a real socket:

```erlang
start_echo() ->
    {ok, _} = application:ensure_all_started(ws),
    ws_h1_tcp_server:start_link(
        #{port         => 0,                 %% 0 = OS-picked port
          handler      => greet_handler,
          handler_opts => #{}
         }).
```

`start_link/1` returns `{ok, Pid}` when the listen socket is bound.
Ask the server for its actual port with `ws_h1_tcp_server:port/1`:

```erlang
{ok, Server} = start_echo(),
{ok, Port}   = ws_h1_tcp_server:port(Server).
```

Stop it with `ws_h1_tcp_server:stop/1`.

## Running a client

```erlang
-module(client_relay).
-behaviour(ws_handler).
-export([init/2, handle_in/2, handle_info/2, terminate/2]).

init(_Req, #{notify := Pid} = State) when is_pid(Pid) ->
    {ok, State}.

handle_in(Frame, State = #{notify := Pid}) ->
    Pid ! {ws, Frame},
    {ok, State}.

handle_info(_, State) -> {ok, State}.
terminate(_, _) -> ok.
```

Connect:

```erlang
talk(Url) ->
    {ok, _} = application:ensure_all_started(ws),
    {ok, Conn} = ws:connect(Url,
        #{handler      => client_relay,
          handler_opts => #{notify => self()}}),
    ws:send(Conn, {text, <<"hello">>}),
    receive
        {ws, {text, Reply}} -> Reply
    after 5000 ->
        ws:close(Conn, 1000, <<>>),
        timeout
    end.
```

`ws:connect/2` supports `ws://` and `wss://`. Full option list:

| Key              | Default  | Purpose                             |
|------------------|----------|-------------------------------------|
| `handler`        | required | handler module                      |
| `handler_opts`   | `#{}`    | passed to `init/2`                  |
| `subprotocols`   | `[]`     | offered in `Sec-WebSocket-Protocol` |
| `extensions`     | `[]`     | offered in `Sec-WebSocket-Extensions` |
| `origin`         | unset    | `Origin:` header                    |
| `extra_headers`  | `[]`     | verbatim extra request headers      |
| `timeout`        | 15000    | connect, then handshake read (ms)   |
| `ssl_opts`       | see note | extra `ssl:connect` options         |
| `tcp_opts`       | `[]`     | `gen_tcp` options, `ws://` and `wss://` |
| `happy_eyeballs` | `true`   | race a host name's addresses (RFC 8305) |
| `family`         | `any`    | resolve `inet` or `inet6` only      |
| `connection_attempt_delay` | 250 | ms between two attempts in the race |
| `parser_opts`    | `#{}`    | `ws_frame:init_parser/1` options    |
| `compress`       | `false`  | offer permessage-deflate (RFC 7692) |
| `idle_timeout`   | 60000    | see [Limits and timeouts](#limits-and-timeouts) |
| `close_timeout`  | 5000     | see [Limits and timeouts](#limits-and-timeouts) |

**TLS defaults.** `wss://` connects with `verify_peer` + OS CA trust
+ SNI; pass `ssl_opts => [...]` to override any key (the user's
`ssl_opts` win). The certificate is checked against the host name in
the URL, whichever of its addresses answered.

**Host names and addresses.** A host name is looked up for both IPv6
and IPv4, and its addresses are raced the way RFC 8305 (Happy
Eyeballs) describes, as erlang_quic does: IPv6 and IPv4 alternate,
IPv6 first; the next address is tried after
`connection_attempt_delay` (250 ms) or as soon as an attempt fails,
while the earlier attempts keep going; the first to connect is used
and the others are closed. A broken IPv6 path therefore costs you
250 ms, not your whole timeout. With `happy_eyeballs => false` the
addresses are tried one after the other, each with an equal share of
the time left.

The lookups, the connects and the TLS handshake share `timeout`; then
the HTTP upgrade gets `timeout` again. An IP literal
(`ws://127.0.0.1:8080/`, `ws://[::1]:8080/`) is connected to directly.
The request's `Host` header always carries the name and port from the
URL.

`tcp_opts` go to the TCP socket, for `ws://` and `wss://` alike. Use
them for keepalive or a source address (`{ip, Addr}`). To use one
family only, set `family => inet` or `family => inet6`; `inet` or
`inet6` in `tcp_opts`, or a source address of one family, does the
same when `family` is not set. TCP options you already pass in
`ssl_opts` still reach the socket; when both set one, `tcp_opts` wins.

```erlang
ws:connect(Url,
    #{handler      => my_handler,
      handler_opts => #{},
      tcp_opts     => [inet, {keepalive, true}]}).
```

## Sending frames from the outside

Anything that has a handle on the session pid can push frames into
the connection:

```erlang
ws:send(Conn, {text, <<"tick">>}),
ws:send(Conn, [{text, <<"a">>}, {binary, <<1,2,3>>}]).
```

A list sends frames in order. This is also the standard idiom for
cross-process fan-out — route a message to the session pid and
return a `{reply, Frame, State}` from `handle_info/2` so the frame
reaches the peer:

```erlang
handle_info({push, Text}, State) ->
    {reply, {text, Text}, State}.
```

## Closing the connection

```erlang
ws:close(Conn, 1000, <<"bye">>).
```

That sends a close frame to the peer, switches the session into
`closing` state, and — once the peer's close frame arrives or the
socket closes — exits the session normally.

If the peer initiates the close, the session echoes a close frame
back (once) and terminates. Your handler's `terminate/2` is called
with `{remote, Code, Reason}`, or `remote` if the peer's close frame
had no status code. [errors.md](errors.md#what-terminate2-receives)
lists every reason `terminate/2` can receive.

Pass a code that is valid on the wire (`ws_close:valid_on_wire/1`):
1000 to 1003, 1007 to 1014, or 3000 to 4999. RFC 6455 forbids sending
1005, 1006 and 1015; the session sends any code that is not valid as
1002 (protocol error) and keeps your reason.

## Subprotocols and extensions

Server-side, tell `ws_h1_tcp_server` (or your embedder) which
subprotocols you accept; the first client-offered match wins and is
echoed back in the 101 response:

```erlang
{ok, _} = ws_h1_tcp_server:start_link(
    #{port => 0,
      handler => my_handler, handler_opts => #{},
      subprotocols => [<<"chat.v2">>, <<"chat">>]}).
```

Client-side, offer a list and inspect the negotiated subprotocol in
the handler's `init/2` via the `Req` map — it contains the parsed
101 response under `response`:

```erlang
init(#{response := #{subprotocol := Sub}} = _Req, State) ->
    io:format("server picked ~s~n", [Sub]),
    {ok, State};
init(_Req, State) ->
    {ok, State}.
```

The only extension the library runs is permessage-deflate (RFC 7692).
On the client, set `compress => true`: the session compresses in both
directions if the server agrees. On the server, pass the offered
`extensions` from the validated request to `ws_deflate:negotiate/2`;
on `{ok, Header, Negotiated}`, put `Header` in the 101 with
`ws_h1_upgrade:response_headers(Info, #{extensions => [Header]})` and
pass `deflate => Negotiated` to `ws:accept/6`;
[embedding](embedding.md#compression-permessage-deflate) has the code.
`ws_h1_tcp_server` does not negotiate compression. Other extensions
are passed through as strings and not run.

## TLS (`wss://`)

Listener side:

```erlang
{ok, _} = ws_h1_tcp_server:start_link(
    #{port    => 0,
      handler => my_handler, handler_opts => #{},
      tls     => [{cert, CertDer}, {key, {'RSAPrivateKey', KeyDer}},
                  {versions, ['tlsv1.3']}]}).
```

Client side: just use a `wss://` URL. To disable verification in tests:

```erlang
ws:connect(<<"wss://127.0.0.1:8443/">>,
    #{handler => my_handler,
      handler_opts => #{},
      ssl_opts => [{verify, verify_none}]}).
```

## Limits and timeouts

`ws_frame:init_parser/1` takes `max_frame` and `max_message`; wire
them through `parser_opts` in `ws:accept/6` or `ws:connect/2`:

```erlang
ws:connect(Url,
    #{handler     => my_handler,
      handler_opts => #{},
      parser_opts => #{max_frame => 1024 * 1024,
                       max_message => 16 * 1024 * 1024}}).
```

Exceeding `max_frame` aborts the session with close code **1009
Message Too Big** and closes the socket.

The session also enforces two timeouts, set through the same options
map on `ws:accept/6` / `ws:connect/2` (and `ws_h1_tcp_server:start_link/1`).
Both accept `infinity` to disable:

- `idle_timeout` (default 60000 ms), reset on every inbound frame. On
  expiry the session closes with **1001 Going Away**. Long-lived idle
  connections should send periodic pings or set
  `idle_timeout => infinity`.
- `close_timeout` (default 5000 ms): once the session has sent a close
  frame, how long it waits for the peer's close echo before dropping
  the socket.

## Bringing your own HTTP layer

`ws_h1_tcp_server` is a reference. Real embedders wire `ws:accept/5`
directly from the point where their HTTP/1.1, HTTP/2, or HTTP/3 stack
has finished parsing the upgrade request. See
[docs/embedding.md](embedding.md) for the four integration patterns.
