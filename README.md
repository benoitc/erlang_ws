# erlang_ws

[![CI](https://github.com/benoitc/erlang_ws/actions/workflows/ci.yml/badge.svg)](https://github.com/benoitc/erlang_ws/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/erlang_ws.svg)](https://hex.pm/packages/erlang_ws)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

WebSocket protocol library for Erlang. Pure-Erlang, no runtime
dependencies.

- **RFC 6455** — WebSocket over HTTP/1.1 (client + server).
- **RFC 8441** — Bootstrapping WebSockets with HTTP/2 (extended
  CONNECT) — pseudo-header validation helpers; integration lives in
  the embedder (`erlang_h2`).
- **RFC 9220** — Bootstrapping WebSockets with HTTP/3 — same helpers,
  exposed under `ws_h3_upgrade`.
- **RFC 7692** — permessage-deflate negotiation + codec.

`erlang_ws` is a protocol library, **not a server**. Embedders
(`erlang_h1`, `erlang_h2`, `erlang_quic/h3`, Livery, Cowboy, ...) own
the HTTP layer and the stream handle, call the upgrade validators,
and hand the stream over to a session via a transport callback.

The hex.pm package is `erlang_ws`; the OTP application and module
atoms are `ws`. Call sites write `ws:accept/5`, `ws:connect/2`, etc.

## Quickstart

Three runnable examples live in
[`examples/`](https://github.com/benoitc/erlang_ws/tree/main/examples):

- `echo_server.erl` — echoes every text / binary frame.
- `echo_client.erl` — synchronous send-and-wait client.
- `chat_server.erl` — broadcast chat server (`pg`-backed).

Each is ~50 lines and directly exercised by `ws_examples_SUITE`. The
examples use the bundled reference HTTP/1.1 listener,
`ws_h1_tcp_server` — a small `gen_tcp` acceptor loop that validates
the upgrade request and hands the stream to `ws:accept/5`. Embedders
with a full HTTP stack replace it with their own upgrade path.

### Echo server (excerpt from `examples/echo_server.erl`)

```erlang
-module(echo_server).
-behaviour(ws_handler).
-export([run/0, init/2, handle_in/2, handle_info/2, terminate/2]).

run() ->
    {ok, _} = application:ensure_all_started(ws),
    {ok, _} = ws_h1_tcp_server:start_link(
        #{port => 8080, handler => ?MODULE, handler_opts => #{}}).

init(_Req, State)              -> {ok, State}.
handle_in({text, D}, State)    -> {reply, {text, D}, State};
handle_in({binary, D}, State)  -> {reply, {binary, D}, State};
handle_in(_, State)            -> {ok, State}.
handle_info(_, State)          -> {ok, State}.
terminate(_, _)                -> ok.
```

Run it:

```shell
rebar3 as test compile
erl -pa _build/test/lib/ws/ebin _build/test/lib/ws/examples \
    -s echo_server run -noshell
```

### Client (excerpt from `examples/echo_client.erl`)

```erlang
send(Url, Msg) ->
    {ok, _} = application:ensure_all_started(ws),
    {ok, Conn} = ws:connect(Url,
        #{handler      => ?MODULE,
          handler_opts => #{notify => self()}}),
    ok = ws:send(Conn, {text, Msg}),
    receive {echo, Bin} -> ws:close(Conn, 1000, <<>>), {ok, Bin}
    after 5000         -> {error, timeout}
    end.
```

Usage:

```erlang
1> echo_client:send(<<"ws://127.0.0.1:8080/">>, <<"hello">>).
{ok, <<"hello">>}
```

## Where to go next

- You want to write a handler and run a server or client: read
  [docs/guide.md](docs/guide.md). Every snippet in it is tested.
- The words handler, session, transport or embedder are new: read
  [docs/concepts.md](docs/concepts.md) first.
- You wire `erlang_ws` into your own HTTP/1.1, HTTP/2 or HTTP/3 stack:
  read [docs/embedding.md](docs/embedding.md).
- Something failed: [docs/errors.md](docs/errors.md) lists every error
  reason, close code and what `terminate/2` receives.
- What the library covers and what it leaves to you:
  [docs/features.md](docs/features.md).
- You want to change the library: [docs/architecture.md](docs/architecture.md),
  then [CONTRIBUTING.md](CONTRIBUTING.md).

The API reference is on hexdocs; build it locally with `rebar3 ex_doc`.

## Tests

`rebar3 eunit`, `rebar3 proper -m ws_prop_tests` and `rebar3 ct` run
the unit, property and end-to-end suites. The
[Autobahn testsuite] runs with
`WS_RUN_AUTOBAHN=1 rebar3 ct --suite=test/ws_compliance_SUITE` and
needs docker. [CONTRIBUTING.md](CONTRIBUTING.md) lists every check CI
runs.

## Embedder integration notes

- **HTTP/2.** The embedder's HTTP/2 stack must advertise
  `SETTINGS_ENABLE_CONNECT_PROTOCOL = 1` before RFC 8441 extended
  CONNECT is accepted. `erlang_h2` exposes this as the
  `enable_connect_protocol => true` server option.
- **HTTP/3.** `erlang_quic/h3` already enforces RFC 9220 validation.
  The `ws_h3_upgrade` helpers are there so embedders validate via the
  same surface and surface the same typed errors.
- **Stream handover.** Embedders supply a `ws_transport`
  implementation whose `classify/2` maps their stream messages to the
  canonical `{ws_data | ws_closed | ws_error, Handle, ...}` shape.

## License

Apache-2.0. See [LICENSE](LICENSE).

[Autobahn testsuite]: https://github.com/crossbario/autobahn-testsuite
