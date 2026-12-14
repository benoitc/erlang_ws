# Contributing

This page tells you how to build and test `erlang_ws`, what CI checks
before a change can merge, and where to start for the common kinds of
change. Read [architecture](docs/architecture.md) first if you have
not: it maps the design to the modules named below.

## Build and test

You need Erlang/OTP and rebar3; CI tests OTP 28 and 29. These are
the checks CI runs; run them before you open a pull request:

```shell
rebar3 compile
rebar3 eunit
rebar3 proper -m ws_prop_tests
rebar3 ct
rebar3 xref
rebar3 dialyzer
```

Run one suite or one case while you work:

```shell
rebar3 ct --suite=test/ws_session_SUITE --case=echo_text
rebar3 eunit --module=ws_frame_tests
```

The Autobahn compliance run needs docker and pulls a large image, so
it only runs when you ask for it (CI runs it on every pull request):

```shell
WS_RUN_AUTOBAHN=1 rebar3 ct --suite=test/ws_compliance_SUITE
```

The report lands under `_build/test/logs`. Every case must end `OK`,
`NON-STRICT` or `INFORMATIONAL`.

## Documentation

- Code in `README.md`, `docs/guide.md` and `docs/errors.md` is run by
  `ws_docs_snippets_SUITE`. If you change a snippet, change its test;
  if you add one, add a test.
- Write in the second person, task first: what the page is for, then
  the steps.
- Generate the HTML docs with `rebar3 ex_doc`; new pages under `docs/`
  go in the `extras` list in `rebar.config`.

## CHANGELOG

Add a line under `## [Unreleased]` in `CHANGELOG.md`, under `Fixed`,
`Added` or `Changed`. Say in plain words what was wrong or what is
new and what it means for someone using the library. No code, no
internal function names.

## Releases

You do not bump the version, move entries out of `[Unreleased]`, tag
or publish: the maintainer cuts releases. Your part is the CHANGELOG
line above, and saying in the pull request when a change breaks
existing callers, so the release gets the right version number.

## If you want to...

**Change how a frame is parsed or rejected.** The rule belongs in
`ws_frame` (`decode_header/4` for the header, `handle_frame/9` for
the payload and fragmentation). Add the accept and the reject case to
`ws_frame_tests`, run `ws_prop_tests`, then Autobahn. Cite the RFC
section next to the rule.

**Change the session lifecycle, the close handshake or a timeout.**
Read the state table in [architecture](docs/architecture.md#the-session-state-machine)
and the `ready_wait` comment in `src/ws_session.erl`. Tests go in
`ws_session_SUITE`. The `early_*` and `*_in_ready_wait_*` cases show
how to start a session with `ws_session:start/1` over a loopback
socket pair and decide yourself when it is activated.

**Add a transport.** Implement the `ws_transport` behaviour; copy
`ws_transport_gen_tcp` for a pull transport. Read
[pull and push transports](docs/concepts.md#pull-and-push-transports).
Test it by driving `ws_session:start/1` directly, as
`ws_session_SUITE` does.

**Add an option to `ws:accept/6` or `ws:connect/2`.** Add it to
`accept_opts()` in `ws` (or the options in `ws_client`) and to
`start_opts()` in `ws_session`, then to the option table in
`docs/guide.md`.

**Add a handshake check.** `ws_h1_upgrade` or `ws_h2_upgrade`, and the
matching `_tests` module. Add the new error reason to
`docs/errors.md`.

**Change how the client reaches a host** (name lookup, address order,
the Happy Eyeballs race, timeouts). That is `ws_happy`; the options
that feed it (`family`, `happy_eyeballs`, `connection_attempt_delay`,
`tcp_opts`) are read in `ws_client`. `ws_client_dial_SUITE` serves
test names from the VM's hosts table (`inet_db`, lookup `[file]`), so
no test leaves the host; `ws_happy_tests` drives the race with a fake
connect function to check the order, the delay, the timeout and that
losing sockets are closed.

**Change permessage-deflate.** Negotiation and the codec are in
`ws_deflate`; the session applies it in `encode_out/3`,
`init_deflate_state/3` and the `compressed` branch of
`handle_message/3`. Tests: `ws_deflate_tests`, `ws_client_SUITE`.

**Debug a connection.** Trace the session's state functions and you
see every event it handles:

```erlang
dbg:tracer(),
dbg:p(all, c),
dbg:tpl(ws_session, ready_wait, 3, []),
dbg:tpl(ws_session, open, 3, []),
dbg:tpl(ws_session, closing, 3, []).
```

## Pull requests

Keep one change per pull request. Say what was wrong and why it
matters, and how you fixed it; reviewers read the code for the rest.
A change to frame parsing, the handshakes or the session state
machine also says which specification version it was checked against
and that Autobahn still passes.
