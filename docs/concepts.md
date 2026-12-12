# Concepts

This page gives you the vocabulary and the mental model the rest of
the documentation uses: what a handler, a session and a transport
are, how a session moves from the handshake to the close, and what
the library guarantees about ordering. Read it before the
[guide](guide.md) if the words are new to you, and before
[embedding](embedding.md) if you wire `erlang_ws` into an HTTP stack.

- [The pieces](#the-pieces)
- [Words used in these docs](#words-used-in-these-docs)
- [Session lifecycle](#session-lifecycle)
- [Pull and push transports](#pull-and-push-transports)
- [Bytes read past the handshake](#bytes-read-past-the-handshake)
- [Server and client](#server-and-client)

## The pieces

`erlang_ws` is divided into four layers; each talks only to the one
directly below it.

```
┌─────────────────────────────────────────┐
│  ws_handler callback module (your code) │
├─────────────────────────────────────────┤
│  ws_session  (gen_statem)               │
├─────────────────────────────────────────┤
│  ws_frame    (RFC 6455 codec)           │
├─────────────────────────────────────────┤
│  ws_transport  (gen_tcp / ssl / H2 / H3)│
└─────────────────────────────────────────┘
```

- Your **handler** is a module implementing the `ws_handler`
  behaviour. It decides what to do with each message; it never sees
  bytes or sockets.
- The **session** is one process per connection. It reads bytes,
  decodes them, answers pings, runs the close handshake, enforces the
  timeouts, and calls your handler.
- The **codec** (`ws_frame`) turns bytes into messages and messages
  into bytes. It is pure: no processes, no sockets. That keeps the
  protocol rules testable on their own.
- The **transport** hides what carries the bytes: a TCP socket, a TLS
  socket, or one stream of an HTTP/2 or HTTP/3 connection. The
  session only knows the `ws_transport` callbacks.

Beside these sit the **upgrade helpers** (`ws_h1_upgrade`,
`ws_h2_upgrade`, `ws_h3_upgrade`). They validate the HTTP request that
asks for a WebSocket and build the response. They are pure functions
too: the HTTP stack that received the request calls them.

## Words used in these docs

| Word | Meaning |
|-|-|
| Embedder | The code that owns the HTTP layer: your server, Livery, `ws_h1_tcp_server`. It validates the upgrade and hands the stream to a session. |
| Handle | Whatever identifies the stream for the transport: a socket, or `{Conn, StreamId}` for an HTTP/2 stream. The session passes it back to the transport and never looks inside. |
| `classify/2` | The transport callback that sorts every message the session receives: data, peer closed, transport error, or `ignore`. `ignore`d messages go to your handler's `handle_info/2`. |
| `activate` | Two things with one name. `ws_session:activate/1` tells a new session it now owns the stream. `Transport:activate/1` asks the transport for the next batch of bytes. |
| Role | `server` or `client`. It decides the masking direction: a client masks what it sends, a server must receive masked frames. |
| `initial_data` | Bytes the embedder read past the end of the handshake. They are the start of the WebSocket stream. |

## Session lifecycle

A session goes through three states:

```
init/2 ok
   │
   ▼
ready_wait ──you close──────────► closing ──peer's close or close_timeout──► exit
   │                                ▲
   │ ws_session:activate/1          │
   ▼                                │
 open ──you close, or idle_timeout──┘
   │
   └──peer closes──► echo its close, exit
```

- **`init/2`** runs inside `ws_session:start/1`. Frames it returns are
  sent at once. If it returns `{stop, ...}` the session never starts.
- **`ready_wait`**: the session exists but does not own the stream
  yet. The embedder is still transferring ownership
  (`controlling_process/2`). `ws:send/2` and `ws:close/3` work. Every
  other event (a message to the session, a call, stream data from a
  push transport) is held.
- **`open`**: entered on `ws_session:activate/1`. The session first
  parses `initial_data`, then replays what it held in `ready_wait` in
  arrival order, then reads the stream. Frames go both ways; your
  handler is called for each message and each Erlang message.
- **`closing`**: you closed (or the idle timeout did): a close frame
  was sent. The session waits for the peer's close frame or for
  `close_timeout`, then exits. When the peer closes first, the session
  echoes its close frame and exits at once, without this state. Erlang
  messages that arrive now are dropped: the handler can no longer
  reply.

If the session stops in `ready_wait` (the embedder gave up, the
transport failed), what it held is dropped with the process.

## Pull and push transports

A transport delivers bytes to the session as Erlang messages. It can
do that in two ways:

- **Pull**: one batch per `Transport:activate/1` call. `gen_tcp` and
  `ssl` work this way through `{active, once}`. The session asks for
  the next batch only after it has handled the last one, so a slow
  handler slows the peer down through TCP.
- **Push**: data arrives as it comes; `activate/1` does nothing. HTTP/2
  and HTTP/3 stream transports usually work this way, because the
  connection's flow-control windows already bound what a peer can send.

The session works with both. With a push transport, data can reach
the session before it is activated; it is held and parsed in order
once the session opens.

## Bytes read past the handshake

When the embedder reads the HTTP request (or a client reads the 101
response), one read can return more than the headers: the first
WebSocket frame may be in the same TCP segment. Those bytes belong to
the session. Pass them as `initial_data`; the session parses them
before anything else. Do not send them to the session as a fake
socket message: the order would be left to chance.

## Server and client

Both sides run the same `ws_session`. What differs:

- The server validates the upgrade request (`ws_h1_upgrade` or
  `ws_h2_upgrade`) and starts the session with `ws:accept/5,6`.
- The client builds the request, validates the response, and starts
  the session from `ws:connect/2` (HTTP/1.1 only; for H2 or H3 see
  [embedding](embedding.md#starting-the-session-yourself)).
- The client masks every frame it sends; the server rejects unmasked
  frames and never masks its own.

Next: the [guide](guide.md) to write a handler, or
[embedding](embedding.md) to connect your HTTP stack.
