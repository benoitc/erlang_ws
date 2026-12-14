# Embedding

`erlang_ws` does not ship an HTTP server. It plugs into whatever
HTTP/1.1, HTTP/2, or HTTP/3 stack owns the underlying stream. This
page gives you the four integration patterns we know about.

- [The contract](#the-contract)
- [HTTP/1.1: from request headers to `ws:accept/5`](#http11-from-request-headers-to-wsaccept5)
- [HTTP/2: RFC 8441 extended CONNECT](#http2-rfc-8441-extended-connect)
- [HTTP/3: RFC 9220 extended CONNECT](#http3-rfc-9220-extended-connect)
- [Starting the session yourself](#starting-the-session-yourself)
- [Writing your own transport](#writing-your-own-transport)

## The contract

Every embedder does four things:

1. **Parse the upgrade request.** Your HTTP stack hands you request
   method, target, and headers (HTTP/1.1) or pseudo-headers
   (HTTP/2, HTTP/3).
2. **Validate.** Call `ws_h1_upgrade:validate_request/1,2` or
   `ws_h2_upgrade:validate_request/1,2` (`ws_h3_upgrade` delegates
   to the H2 shape). On success you get a map carrying the key,
   accept value, offered subprotocols, extensions, and optionally
   the chosen subprotocol.
3. **Write the 101 / 200 response.** `response_headers/1,2` returns
   the header list; your stack serialises it.
4. **Hand the stream to the session.** Call
   `ws:accept(TransportMod, Handle, Req, HandlerMod, HandlerOpts)`.
   The session takes ownership of the stream and drives the codec
   from there.

The only requirement on `TransportMod` is that it implements the
`ws_transport` behaviour (below).

## HTTP/1.1: from request headers to `ws:accept/5`

You already have `Method`, `Path`, `Headers`. Given a raw
`gen_tcp` socket:

```erlang
upgrade(Sock, Headers) ->
    case ws_h1_upgrade:validate_request(Headers,
             #{required_subprotocols => [<<"chat">>]}) of
        {ok, Info} ->
            Resp = ws_h1_upgrade:response_headers(Info),
            ok = gen_tcp:send(Sock, format_101(Resp)),
            ws:accept(ws_transport_gen_tcp, Sock,
                      #{headers => Headers, upgrade_info => Info},
                      chat_handler, #{});
        {error, Reason} ->
            gen_tcp:send(Sock, format_4xx(400, Reason)),
            gen_tcp:close(Sock)
    end.

format_101(Hdrs) ->
    [<<"HTTP/1.1 101 Switching Protocols\r\n">>,
     [[N, <<": ">>, V, <<"\r\n">>] || {N, V} <- Hdrs],
     <<"\r\n">>].

format_4xx(Code, Reason) ->
    Body = iolist_to_binary(io_lib:format("~p", [Reason])),
    [<<"HTTP/1.1 ">>, integer_to_binary(Code), <<" Bad Request\r\n",
       "Content-Length: ">>, integer_to_binary(byte_size(Body)),
       <<"\r\nConnection: close\r\n\r\n">>, Body].
```

A couple of gotchas learned the hard way:

- `ws:accept/5` starts the session with `ws_session:start/1` (no
  link) because the typical embedder spawns a short-lived handler
  process that dies after the accept. If you want the session tied
  to *your* process, monitor `Pid` and act on `DOWN` messages.
- Any bytes you read past the `\r\n\r\n` blank line while parsing
  the request are the peer's first WebSocket frame. Hand them to
  `ws:accept/6` as `initial_data`:

  ```erlang
  ws:accept(ws_transport_gen_tcp, Sock, Req, chat_handler, #{},
            #{initial_data => Rest}).
  ```

  The session replays them before it arms the socket, so they stay
  ahead of anything the peer sends next. Posting them to the session
  as a `{tcp, Handle, Rest}` message instead leaves the order to
  chance and only works for transports whose message shape you can
  forge.
- Don't switch the socket to active mode before calling
  `ws:accept/5`. The session handles that after
  `controlling_process/2`.

### Compression (permessage-deflate)

`ws_h1_tcp_server` does not negotiate permessage-deflate; your upgrade
code does it when you want compressed sessions. Pass the extensions
the client offered to `ws_deflate:negotiate/2`; on `{ok, Header,
Negotiated}`, put `Header` in the 101 and give `Negotiated` to
`ws:accept/6`, and the session compresses and inflates from then on.
On `ignore` (nothing acceptable offered), answer without the header.

```erlang
upgrade_with_deflate(Sock, Headers, Handler) ->
    {ok, Info} = ws_h1_upgrade:validate_request(Headers),
    {RespOpts, AcceptOpts} =
        case ws_deflate:negotiate(maps:get(extensions, Info), #{}) of
            {ok, ExtHeader, Negotiated} ->
                {#{extensions => [ExtHeader]}, #{deflate => Negotiated}};
            ignore ->
                {#{}, #{}}
        end,
    Resp = ws_h1_upgrade:response_headers(Info, RespOpts),
    ok = gen_tcp:send(Sock, format_101(Resp)),
    ws:accept(ws_transport_gen_tcp, Sock, #{headers => Headers},
              Handler, #{}, AcceptOpts).
```

`ws_deflate:negotiate/2` takes your policy as its second argument
(context takeover, window bits, compression level). The inflated size
of a message is bounded by the parser's `max_message`, so a
compression bomb is cut off like an oversized message.

For a ready-made version of this pattern, read
`src/ws_h1_tcp_server.erl` — it's the exact code above wrapped in an
acceptor loop.

## HTTP/2: RFC 8441 extended CONNECT

Extended CONNECT is **opt-in**. Your HTTP/2 stack must advertise
`SETTINGS_ENABLE_CONNECT_PROTOCOL = 1` at connection setup
(`erlang_h2` exposes this as the `enable_connect_protocol => true`
server option).

When the stack gives you the pseudo-headers of a CONNECT stream
carrying `:protocol = websocket`:

```erlang
upgrade_h2(StreamPseudoHdrs, RegularHdrs, H2Stream) ->
    All = StreamPseudoHdrs ++ RegularHdrs,
    case ws_h2_upgrade:validate_request(All) of
        {ok, Info} ->
            RespHdrs = ws_h2_upgrade:response_headers(Info),
            ok = h2:send_response(H2Stream, RespHdrs, no_body),
            ws:accept(my_h2_transport, H2Stream,
                      #{headers => All, upgrade_info => Info},
                      chat_handler, #{});
        {error, Reason} ->
            h2:send_response(H2Stream,
                [{<<":status">>, <<"400">>}], {body, io_lib:format("~p", [Reason])})
    end.
```

Your `my_h2_transport` module implements `ws_transport` and wraps
the HTTP/2 stream handle — `send/2` translates to `h2:send_data/3`
with `end_stream=false`, `classify/2` turns inbound H2 DATA frame
messages into `{ws_data, Handle, Bin}`, and so on.

Client side, `ws_client` does not cover H2 yet. Build the request
pseudo-headers with `ws_h2_upgrade:client_request/4`, send them on an
extended-CONNECT stream, check the 2xx response with
`ws_h2_upgrade:validate_response/2`, then start the session yourself
with `role => client` as shown in
[Starting the session yourself](#starting-the-session-yourself).
`ws:accept` always starts a server session.

## HTTP/3: RFC 9220 extended CONNECT

RFC 9220 reuses the RFC 8441 pattern over HTTP/3 streams. `erlang_quic`
already implements the wire-level parts, including advertising
`SETTINGS_ENABLE_CONNECT_PROTOCOL` in H3 SETTINGS and validating
incoming extended CONNECT streams.

`ws_h3_upgrade` is a thin delegation to `ws_h2_upgrade` because the
pseudo-header shape is identical; the difference is the transport
(QUIC streams instead of H2 streams). Wire it up the same way as H2
above, substituting your H3 stream helpers.

## Hardening

`erlang_ws` defends the parts of the protocol it owns. A handful of
decisions remain with the embedder — they depend on the rest of your
HTTP stack and your deployment environment.

- **Handshake size.** `ws_h1_tcp_server` and `ws_client` each cap
  pre-upgrade byte accumulation at 64 KiB (`max_handshake_size`
  option). Full HTTP stacks usually have their own limit (for example
  `h1_max_header_list_size`); apply whichever is tighter.
- **Handshake timeout.** Default 15 000 ms on both sides. A slow
  client is a cheap DoS; tune `timeout` if you terminate WebSockets
  in front of a large connection pool.
- **Per-frame / per-message size.** Tune `parser_opts => #{max_frame
  => _, max_message => _}` on `ws:accept/6` / `ws:connect/2`.
  Defaults: 16 MiB frame, 64 MiB message. Exceeding either aborts
  with close code 1009.
- **Concurrent connections.** Neither `ws_h1_tcp_server` nor
  `ws:accept/5` caps the number of live sessions. Gate the accept
  loop (for instance with a semaphore or a Ranch-style conns_sup) in
  front of the library.
- **Origin enforcement.** The library surfaces the `Origin:` header
  in `request_info` but does not check it — embedder concern.
- **permessage-deflate bombs.** `ws_deflate:inflate/4` takes a
  `MaxSize` bound and returns `{error, {inflate_too_big, _}}` past
  it. `inflate/3` uses a 64 MiB default; pass `infinity` only for
  trusted input.
- **TLS.** The client connects with `verify_peer`, OS CA trust, and
  SNI by default; on the server side pass strong cipher / version
  constraints through the `tls` option.
- **Close codes.** Only codes that `ws_close:valid_on_wire/1`
  accepts may traverse the wire; an invalid code from `ws:close/3` or
  from your handler is sent as 1002 (protocol error).

## Starting the session yourself

`ws:accept/5,6` covers the server side. When you need a client
session over your own stream (H2 or H3), or want to link the session
to your process, do the three steps `ws:accept` does:

```erlang
start_session(Transport, Handle, Role, Handler, HandlerOpts) ->
    {ok, Pid} = ws_session:start(#{transport    => Transport,
                                   handle       => Handle,
                                   role         => Role,
                                   handler      => Handler,
                                   handler_opts => HandlerOpts}),
    ok = Transport:controlling_process(Handle, Pid),
    ok = ws_session:activate(Pid),
    {ok, Pid}.
```

What happens between those calls:

- `ws_session:start/1` runs your handler's `init/2`, sends any frames
  it returns, and leaves the session waiting. It does not read yet.
- After `controlling_process/2`, a push transport (see below) may
  already deliver stream data to the session. The session holds it.
- `ws_session:activate/1` opens the session. It first parses
  `initial_data`, if you passed some, then whatever it held, in
  arrival order, then arms the transport.

Until `activate/1`, `ws:send/2` and `ws:close/3` work; every other
message or call to the session is held until it opens. If you stop
the session instead (`ws_session:stop/1`), what it held is dropped
with it. `start/1` does not link; use `start_link/1` to tie the
session to your process.

## Writing your own transport

Implement the `ws_transport` behaviour:

```erlang
-module(my_transport).
-behaviour(ws_transport).

-export([send/2, activate/1, close/1, controlling_process/2, classify/2]).
-export([recv/2, peername/1]).

send(Handle, Iodata)              -> ... ok | {error, term()}.
activate(Handle)                  -> ... ok | {error, term()}.
close(Handle)                     -> ok.
controlling_process(Handle, Pid)  -> ... ok | {error, term()}.

classify({my_msg, H, Bin}, H)    -> {ws_data, H, Bin};
classify({my_closed, H}, H)      -> {ws_closed, H};
classify({my_error, H, R}, H)    -> {ws_error, H, R};
classify(_, _)                   -> ignore.

recv(Handle, Timeout)             -> ... {ok, binary()} | {error, term()}.  %% optional
peername(Handle)                  -> ... {ok, {ip(), port()}} | {error, term()}.  %% optional
```

- `activate/1` asks for the next batch of bytes. A transport works
  in one of two ways:
  - **Pull.** Deliver at most one batch, then wait for the next
    `activate/1`. `gen_tcp` and `ssl` work this way
    (`{active, once}`), so a slow session never has more than one
    batch queued.
  - **Push.** Deliver data as it comes and return `ok` from
    `activate/1`. H2 and H3 stream transports usually work this way,
    because the HTTP/2 or HTTP/3 connection already bounds what a peer
    can send with its flow-control windows. Livery's `livery_ws_h2`
    and `livery_ws_h3` are push transports.

  Both kinds are supported. Either way, deliver nothing to the session
  before `controlling_process/2` has run; the session keeps the order
  of what it receives after that, including data a push transport
  delivers before `ws_session:activate/1`.
- `classify/2` is called from the session's `handle_info` on *every*
  message. Return `ignore` for messages that are not yours — the
  session will dispatch them to the user handler's `handle_info/2`.
- `recv/2` is only used by `ws_client` during its synchronous HTTP/1.1
  handshake. You can omit it if your transport is only ever used
  server-side or is driven through a stream handle (H2/H3).

Reference transports:

- `ws_transport_gen_tcp` — plain TCP (pull).
- `ws_transport_ssl` — OTP `ssl` (pull).

### A push transport

The library ships only pull transports; the H2 and H3 ones live with
your HTTP stack. This one shows the shape of a push transport, with a
process standing for the stream:

```erlang
-module(pipe_transport).
-behaviour(ws_transport).

-export([send/2, activate/1, close/1, controlling_process/2, classify/2]).

%% The handle is a process standing for one stream of a multiplexed
%% connection. It sends {pipe, Stream, {data, Bin}} and
%% {pipe, Stream, closed} to its owner as soon as they happen.

send(Stream, IoData) ->
    Stream ! {send, iolist_to_binary(IoData)},
    ok.

activate(_Stream) ->
    ok.                                   %% push: nothing to ask for

close(Stream) ->
    Stream ! close,
    ok.

controlling_process(Stream, Pid) ->
    Stream ! {owner, Pid},
    ok.

classify({pipe, Stream, {data, Bin}}, Stream) -> {ws_data, Stream, Bin};
classify({pipe, Stream, closed}, Stream)      -> {ws_closed, Stream};
classify(_, _)                                -> ignore.
```

Start the session with it as in
[Starting the session yourself](#starting-the-session-yourself). Data
the stream pushes between `controlling_process/2` and
`ws_session:activate/1` is held and parsed once the session opens.
