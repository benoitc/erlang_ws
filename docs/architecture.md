# Architecture

This page maps the design to the repository. Read it when you want to
change the library: it tells you which module owns which behaviour,
why the boundaries sit where they do, how a connection flows through
the code, and where the tests for each part live. It assumes you have
read [concepts](concepts.md). To build and test, see
[CONTRIBUTING](../CONTRIBUTING.md).

- [Module map](#module-map)
- [Why the boundaries sit here](#why-the-boundaries-sit-here)
- [A connection through the code](#a-connection-through-the-code)
- [The session state machine](#the-session-state-machine)
- [Where each specification lives](#where-each-specification-lives)
- [Tests](#tests)

## Module map

| Module | Kind | Responsibility |
|-|-|-|
| `ws` | Public API | Entry points: `accept/5,6`, `connect/2`, `send/2`, `close/2,3`, `stop/1`. Thin wrappers. |
| `ws_handler` | Public behaviour | The callbacks your code implements. |
| `ws_transport` | Public behaviour | The callbacks a transport implements. |
| `ws_session` | Core | One process per connection: state machine, close handshake, timeouts, handler dispatch, permessage-deflate glue. |
| `ws_frame` | Core | RFC 6455 codec: parse bytes into messages, encode frames, masking, UTF-8 validation. Pure. |
| `ws_close` | Core | Which close codes are valid on the wire, and their names. Pure. |
| `ws_deflate` | Core, extension | RFC 7692: negotiation and the zlib codec. Pure apart from the zlib streams. |
| `ws_h1_upgrade` | Public helper | HTTP/1.1 upgrade: validate request and response, build headers, accept key. Pure. |
| `ws_h2_upgrade` | Public helper | RFC 8441 extended CONNECT: validate, build headers. Pure. |
| `ws_h3_upgrade` | Public helper | RFC 9220: same shape as HTTP/2, delegates to `ws_h2_upgrade`. |
| `ws_client` | Integration | `ws://` and `wss://` client: options, TLS, HTTP/1.1 handshake, start a client session. |
| `ws_happy` | Implementation detail | How the client reaches a host over TCP: name lookup for both families and the Happy Eyeballs race (RFC 8305), like `quic_happy` in erlang_quic. |
| `ws_transport_gen_tcp`, `ws_transport_ssl` | Adapters | Pull transports over `gen_tcp` and `ssl`. |
| `ws_h1_tcp_server` | Reference, support | Small HTTP/1.1 acceptor used by the examples and the tests. Not meant for production traffic. |
| `ws_app`, `ws_sup` | Support | The `ws` application; the supervisor has no children. |

## Why the boundaries sit here

- **The codec is pure** so that every protocol rule (masking, length
  encoding, fragmentation, UTF-8, close codes) can be tested without
  a socket, by unit tests and PropEr, and checked by Autobahn end to
  end. If you change how a frame is accepted or rejected, the change
  belongs in `ws_frame` and nowhere else.
- **The session does not know the carrier.** It talks to the stream
  only through `ws_transport`, so the same session runs over TCP, TLS,
  an HTTP/2 stream or an HTTP/3 stream. The embedder decides; the
  library ships only the two TCP-based transports.
- **The upgrade helpers do no I/O.** HTTP stacks parse requests their
  own way; the helpers take headers and return headers or a typed
  error, so any stack can call them.
- **The library has no server.** `ws_h1_tcp_server` exists so the
  examples and tests have something to connect to. Real servers own
  their HTTP layer and call `ws:accept`.
- **Sessions are not supervised by the library.** `ws:accept` starts
  them unlinked because the process that calls it is usually a
  short-lived upgrade handler. The embedder monitors or links them.

## A connection through the code

Server side, with `ws_h1_tcp_server`:

1. `accept_loop/3` accepts a socket and hands it to a new process,
   which runs `serve/3`: optional TLS handshake, then `read_request/5`
   reads the request line and headers.
2. `handshake/7` calls `ws_h1_upgrade:validate_request/1,2`, writes the
   101 with `response_headers/1`, then `start_session/8` calls
   `ws:accept/6` with the bytes read past the headers as
   `initial_data`.
3. `ws:accept/6` calls `ws_session:start/1` (the handler's `init/2`
   runs here), transfers the socket with `controlling_process/2`, and
   casts `activate`.
4. The session enters `open`: it parses `initial_data`, replays what
   it held, then calls `Transport:activate/1`. Each batch of bytes
   comes back as a message; `open/3` passes it to `Transport:classify/2`
   and `ws_frame:parse/2`, and `dispatch_messages/3` calls the handler.

Client side, `ws_client:connect/2` does the mirror: `dial/5`,
`upgrade/8` (request, `read_response/4`,
`ws_h1_upgrade:validate_response/2`), `verify_accept/6`, then
`start_session/6` with the bytes read past the 101 as `initial_data`.

`dial/5` opens TCP with `ws_happy:connect/5`. An IP literal is
connected to directly. A name is looked up for IPv6 and IPv4, ordered
by `ws_happy:interleave/2`, then raced by `ws_happy:race/5`: one
process per attempt, a new attempt every `connection_attempt_delay`
or as soon as one fails, the first connected socket handed to the
caller and the other attempts killed, which closes their sockets.
With `happy_eyeballs => false`, `ws_happy:sequential/3` tries the
addresses one after the other instead. For `wss`, TLS then runs over
that socket with the URL's name as SNI, so the certificate is checked
against the name. TCP options found in `ssl_opts` are moved to the
TCP connect (`socket_option/1` in `ws_client`).

## The session state machine

`ws_session` uses `gen_statem` with one function per state. What each
state does with each kind of event:

| Event | `ready_wait` | `open` | `closing` |
|-|-|-|-|
| `activate` cast | go to `open` | ignored | arm the transport (closed before it opened) |
| `send` cast | send | send | ignored |
| `close` cast | send close, go to `closing` | send close, go to `closing` | ignored |
| stream data | held (push transports) | parse, dispatch | parse, dispatch, finish on the peer's close |
| other message | held | handler's `handle_info/2` | dropped |
| call | held | `{error, unknown_call}` | `{error, unknown_call}` |
| idle timeout | | send 1001, go to `closing` | |
| close timeout | | | exit |

"Held" means postponed with `gen_statem`'s `postpone` action: the
events are replayed, in order, when the state changes. Outbound close
frames all pass through `on_wire/1`, which replaces a code that is not
valid on the wire with 1002.

Before you change this table, read the `ready_wait` comment in
`src/ws_session.erl`: the order in which coalesced bytes, held events
and new stream data are processed depends on it.

## Where each specification lives

| Specification | Code |
|-|-|
| RFC 6455 framing, masking, UTF-8 (§5) | `ws_frame` |
| RFC 6455 opening handshake (§4) | `ws_h1_upgrade` |
| RFC 6455 closing handshake (§7) | `ws_session` (`initiate_close/3`, `handle_close_received/3`), `ws_close` |
| IANA close code registry | `ws_close`, `include/ws.hrl` |
| RFC 7692 permessage-deflate | `ws_deflate`, plus `encode_out/3`, `init_deflate_state/3` and the `compressed` branch of `handle_message/3` in `ws_session` |
| RFC 8441 (HTTP/2) | `ws_h2_upgrade` |
| RFC 9220 (HTTP/3) | `ws_h3_upgrade` |
| RFC 8305 Happy Eyeballs | `ws_happy` |

## Tests

| Area | Tests |
|-|-|
| Codec | `ws_frame_tests`, `ws_prop_tests` (PropEr), `ws_compliance_SUITE` (Autobahn) |
| Close codes | `ws_close_tests`, `ws_security_SUITE` |
| Handshakes | `ws_h1_upgrade_tests`, `ws_h2_upgrade_tests`, `ws_h3_upgrade_tests` |
| Compression | `ws_deflate_tests`, `ws_client_SUITE` |
| Session | `ws_session_SUITE`, `ws_security_SUITE` |
| Client | `ws_client_SUITE`; name lookup, the race, `tcp_opts` and the TLS name check in `ws_client_dial_SUITE`; the race with fake connects in `ws_happy_tests` |
| Examples and reference server | `ws_examples_SUITE` |
| Code in the docs | `ws_docs_snippets_SUITE` |

Handler fixtures used by the suites live next to them in `test/`:
`ws_test_handler` (echo, reports to a test pid), `early_info_handler`
(messages the session before it opens), `stop_on_init_handler`,
`client_forwarder_handler` (`ws_client_SUITE`),
`greeting_server_handler` (sends a frame from `init/2`), `snippet_*`
(the guide's handlers), and the `ws_examples_SUITE_*` helpers.
