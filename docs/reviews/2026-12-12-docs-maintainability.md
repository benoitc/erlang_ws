# Documentation and maintainability review, 2026-12-12

This is the pre-release review of `main` at `0dcbb82` (after PR #8 and
PR #9), before the release that follows 0.5.0. It is a plan: no source
code was changed. You decide which findings must be fixed before the
release and which can wait.

No earlier review exists for this repository; this is the first one.
The next run should update this file instead of starting over.

## Update 2026-12-14, before the release after 0.6.0

What changed since 0.6.0: `f599ac5` ("fix hex publish", on the local
`main` only, not pushed yet) and branch `fix/client-ipv6-dial`
(`ws_client` looks up host names for IPv6 and IPv4 and races their
addresses with Happy Eyeballs; new `tcp_opts`, `happy_eyeballs`,
`family` and `connection_attempt_delay` options).

Findings:

- **U1, fixed on the branch.** `f599ac5` removes `rebar3_hex` from
  `project_plugins`; CI's "Docs + hex build" job runs
  `rebar3 hex build` and has no global plugins, so it would have
  failed with "Command hex not found". The maintainer publishes to Hex
  with a global plugin, so the CI job now installs `rebar3_hex` the
  same way before building the package.
- **U2, done on the branch.** `docs/architecture.md` (module map,
  client flow, specification table, tests table) and
  `CONTRIBUTING.md` ("If you want to change how the client reaches a
  host") describe the address race, `tcp_opts` and the new tests;
  `guide.md` and `errors.md` were updated with the change.
- **U3, done on the branch.** With Happy Eyeballs, `ws_client` would
  have grown from 346 to 616 lines and 21 to 42 functions, with a
  process-based race (about 100 lines of processes, messages and
  timers) inside a module about URLs and HTTP. The race and the name
  lookup moved to `ws_happy` (274 lines, 20 functions), as
  `quic_happy` in erlang_quic and `hackney_happy` in hackney;
  `ws_client` (415 lines, 25 functions) is back to URLs, options, TLS
  and the upgrade.
- **U4, resolved.** The test-only exports went away with the move:
  `ws_happy` exports its helpers for the unit tests, as `quic_happy`
  does.
- **U5, done on the branch, contributor side only.** `CONTRIBUTING.md`
  has a "Releases" section: contributors add a CHANGELOG line and flag
  breaking changes; the maintainer bumps, tags and publishes. The
  maintainer's own procedure stays out of the repository (question 7).

New questions:

6. **Hex plugin.** Answered: the maintainer publishes with a global
   plugin; CI installs one to check the package builds.
7. **Release steps.** Answered: kept out of the repository; only the
   contributor's side is in `CONTRIBUTING.md`.

Questions 3 and 5 from the first review, answered by documentation:

- **3, push transports.** Supported as a first-class case.
  `docs/features.md` says both pull and push transports are
  supported; `docs/embedding.md` has a complete push transport example,
  run by `ws_docs_snippets_SUITE` with data pushed before activation.
  No push transport ships in the library: the H2 and H3 ones stay with
  the HTTP stack.
- **5, deflate on the server.** `ws_h1_tcp_server` does not negotiate
  it, as intended for a reference server; `docs/embedding.md` shows
  how an embedder does (a tested `upgrade_with_deflate/3`), and the
  guide and features page link to it.

Question 4 (why `ws_sup` exists) is still open.

## Status (2026-12-12, after the maintainer's decisions)

The maintainer asked for F1 to F6 and the other doc work to be done
before the release.

- F1: fixed in code. Every close frame the session sends passes
  `ws_close:valid_on_wire/1`; an invalid code goes out as 1002, as the
  docs said. RFC 6455 §7.4.1 forbids sending 1005, 1006 and 1015.
  Checking the current IANA registry also showed 1012, 1013 and 1014
  registered after RFC 6455; they are now accepted.
- F2: `errors.md` has a "What terminate/2 receives" section; the guide
  links to it.
- F3: fixed in code, with one shape as the maintainer chose.
  `{stop, Reason, State}`, the shape the callback type and the guide
  document, used to crash the session; it now refuses the connection
  and calls `terminate/2`. The undocumented `{stop, Reason}` is refused
  as `{bad_return_value, Return}` (a Changed entry in the CHANGELOG).
  livery does not return `stop` from `init/2`.
- F4, F5, F6 and the smaller inaccuracies: fixed in the docs.
- Done from the structure plan: `docs/concepts.md`,
  `docs/architecture.md`, `CONTRIBUTING.md`, README trimmed, the
  embedding transport section rewritten with a tested
  "Starting the session yourself" snippet, `-spec` on the `ws`
  wrappers, the clause map in `ws_frame`.
- Answered: question 1 (validate on send) and question 2
  (`{stop, Reason, State}` only). Still open: questions 3, 4 and 5.
- Not done: moving the deflate glue out of `ws_session` (item 6 of the
  order, only if needed).

## Summary

- The codebase is small and well cut: 16 modules, 3,106 lines with
  comments, no module mixing unrelated concerns. Size is not the
  problem.
- The docs are good for a user who wants an echo server, and weak for
  anyone who wants to understand or change the library. There is no
  page that explains the session lifecycle, the transport contract in
  depth, or how to contribute.
- Six statements in the docs contradict the code. Two of them point to
  possible code bugs rather than doc bugs and need your call (questions
  1 and 2).
- The README and `docs/features.md` carry facts that go stale on every
  release: hard-coded test counts and a duplicated module map.

## Findings that must be decided before the release

These are wrong today. A user who follows the docs gets a different
behaviour from the one described.

| # | Where | The docs say | The code does |
|-|-|-|-|
| F1 | `docs/guide.md` "Closing the connection", `docs/embedding.md` "Hardening" | An invalid close code passed to `ws:close/3` is downgraded to 1002. | `ws_session:initiate_close/3` sends the code as given; `ws_frame:encode/2` does not validate it. Only the echo of a peer's close is downgraded (`close_echo/1`). |
| F2 | `docs/guide.md` "Closing the connection" | When the peer closes, `terminate/2` is called with `normal`. | `terminate/2` receives `{remote, Code, Reason}`, or `remote` for a bare close frame. No doc mentions these shapes. |
| F3 | `docs/guide.md` "A minimal handler", `ws_handler` | Every return shape of `handle_in/2` is legal for `init/2`, so `{stop, Reason, State}`. | `ws_session:init/1` matches `{stop, Reason}` (two elements, as `stop_on_init_handler` returns). `{stop, Reason, State}` from `init/2` crashes with `case_clause`. The callback type does not allow `{stop, Reason}`. |
| F4 | `docs/features.md` "Out of scope" | permessage-deflate is not wired into the session; call the codec from your handler. | The session compresses and inflates when started with `deflate`; the client negotiates it with `compress => true`. |
| F5 | `docs/embedding.md` "Writing your own transport" | `activate/1` must put the stream in pull mode; for H2/H3 it asks for another chunk. | `ws_transport` says push transports may return `ok`, and livery's H2/H3 transports do exactly that. Since PR #8 the session also relies on postponing early events for them. |
| F6 | README "Tests" | 142 EUnit tests, 4 properties, 34 CT cases, `ws_session_SUITE` (10). | 166 EUnit tests, 5 properties, 57 CT cases, `ws_session_SUITE` (17). |

Smaller inaccuracies, safe to fix in the same pass:

- `docs/guide.md` client option table misses `compress`, `idle_timeout`,
  `close_timeout`.
- `docs/embedding.md` HTTP/2 client paragraph ("call `ws:accept/5` from
  the client side with `role => client` ... today you'd drive the
  session by calling `ws_session:start/1`") contradicts itself and does
  not say that you must call `ws_session:activate/1` afterwards.
- README "License" says "once published"; the package is on Hex.
- README "Documentation" says `docs/embedding.md` covers `erlang_h1`,
  Cowboy and Livery; the page names none of them.
- `ws_h1_tcp_server` documents `ip` as `inet:ip_address() | any`; the
  default is `{0,0,0,0}` and `any` is never translated.

## Recommended documentation structure

Read in this order. Each page is short and links to the next.

1. **README.md** (keep, trim). What the library is, who it is for, the
   one-minute echo server, and a "Where to go next" list. Remove the
   test counts and the module map; link to the pages below.
2. **docs/guide.md** (keep, fix F1 to F3 and the option table). Task
   guide for a handler author: write a handler, run a server, run a
   client, send from outside, close, subprotocols, TLS, limits.
3. **docs/concepts.md** (new). The mental model and vocabulary, moved
   out of `guide.md` and extended (see "Concepts" below).
4. **docs/embedding.md** (rewrite the transport section, fix F5). For
   someone wiring an HTTP stack: the contract, H1, H2, H3, writing a
   transport, and the session lifecycle as the embedder sees it
   (`start`, `controlling_process`, `activate`, `initial_data`).
5. **docs/errors.md** (keep). Reference: error reasons, close codes,
   what `terminate/2` receives (add F2 here).
6. **docs/features.md** (keep, fix F4, drop the module map). Scope,
   RFC coverage, hardening, out of scope.
7. **docs/architecture.md** (new). For contributors: how the modules
   fit, the session state machine, where each RFC lives, the
   navigation map below.
8. **CONTRIBUTING.md** (new). How to build, the gates CI runs, how to
   run Autobahn, the doc snippets suite, the "If you want to..." guides.

Main starting point for a new developer: the README's "Where to go
next" list, which sends a handler author to `guide.md`, an embedder to
`embedding.md`, and a contributor to `architecture.md`.

## Existing documents

| Document | Action | Reason |
|-|-|-|
| README.md | Trim | Duplicates the module map and test inventory that `features.md` and CI already hold; the counts rot every release (F6). |
| docs/guide.md | Keep, fix | Good task flow, snippets checked by `ws_docs_snippets_SUITE`. Fix F1 to F3, the option table; move "Mental model" to `concepts.md` and link to it. |
| docs/embedding.md | Rewrite one section | The H1 part is good. The transport section contradicts `ws_transport` (F5) and the H2 client paragraph is muddled. Its snippets are not checked by any test. |
| docs/errors.md | Keep, extend | Accurate. Add the `terminate/2` reasons (F2) and the `{error, unknown_call}` reply added in PR #8. |
| docs/features.md | Keep, fix | Fix F4. Remove the module map (one copy, in `architecture.md`). |
| examples/README.md | Keep | Accurate and short. |
| CHANGELOG.md | Keep | Follows your rules. |

## Missing documents

| Document | Intent | Reader | After reading, you understand | Points to | Detail |
|-|-|-|-|-|-|
| docs/concepts.md | Define the vocabulary before it is used | Anyone new | Handler, session, transport, handle, embedder, `classify`, `activate`, pull and push transports, `initial_data`, the three session states | `guide.md`, `embedding.md` | One page, no code beyond a diagram |
| docs/architecture.md | Map the design to the repository | Contributors | Which module owns what, why the session is separate from the codec, the state machine and its events, where tests live | Source modules, `CONTRIBUTING.md` | Two pages, one state diagram |
| CONTRIBUTING.md | Make a first change safe | Contributors | How to build, test, run Autobahn, keep doc snippets valid, write a CHANGELOG entry | `architecture.md` | Short, task oriented |

## Concepts that need a dedicated explanation

- **The session lifecycle.** `init/2`, then `ready_wait` until the
  embedder calls `activate/1`, then `open`, then `closing`. What is
  served, postponed or dropped in each state. This is the part that
  has produced the last three fixes (coalesced bytes, `initial_data`,
  early messages) and it is documented only in code comments.
- **Pull and push transports.** Why `activate/1` exists, why gen_tcp
  and ssl are pull, why H2/H3 stream transports are usually push, and
  what the session guarantees about ordering in both cases.
- **`initial_data`.** Why bytes read past the handshake must go
  through the session rather than a forged socket message.
- **Server vs client role.** Masking direction, which side validates
  what, and that both run the same `ws_session`.

## Navigation map

| If you are looking at | Module | Tests |
|-|-|-|
| Public API | `ws` | `ws_session_SUITE`, `ws_client_SUITE` |
| Handler contract | `ws_handler` | `ws_test_handler` and the fixtures in `test/` |
| Session state machine, close handshake, timeouts | `ws_session` | `ws_session_SUITE`, `ws_security_SUITE` |
| Frame codec, masking, UTF-8 | `ws_frame` | `ws_frame_tests`, `ws_prop_tests`, `ws_compliance_SUITE` |
| Close codes | `ws_close` | `ws_close_tests` |
| HTTP/1.1 handshake | `ws_h1_upgrade` | `ws_h1_upgrade_tests` |
| HTTP/2 and HTTP/3 handshake | `ws_h2_upgrade`, `ws_h3_upgrade` | `ws_h2_upgrade_tests`, `ws_h3_upgrade_tests` |
| Compression | `ws_deflate`, plus `encode_out/3` and `init_deflate_state/3` in `ws_session` | `ws_deflate_tests`, `ws_client_SUITE` |
| Transports | `ws_transport`, `ws_transport_gen_tcp`, `ws_transport_ssl` | through the CT suites |
| Client connect | `ws_client` | `ws_client_SUITE` |
| Reference server | `ws_h1_tcp_server` | `ws_examples_SUITE`, `ws_security_SUITE` |
| Docs snippets | README, `guide.md`, `errors.md` | `ws_docs_snippets_SUITE` |

The `test/` directory mixes suites and handler fixtures (11 helper
modules next to 11 suites). A line in `CONTRIBUTING.md` saying which
fixture each suite uses is enough; moving files is not needed.

## Module measurements

Lines are total / code without comments and blank lines. "Longest" is
the summed length of all clauses of the function.

| Module | Lines | Functions | Exports | Longest functions | Role |
|-|-|-|-|-|-|
| `ws_frame` | 635 / 477 | 33 | 7 | `handle_frame` 155, `decode_header` 75 | Core |
| `ws_session` | 516 / 359 | 32 | 14 | `open` 61, `handle_message` 43, `closing` 40 | Core |
| `ws_client` | 346 / 264 | 21 | 1 | `start_session` 48, `upgrade` 38 | Public, integration |
| `ws_deflate` | 325 / 240 | 18 | 10 | `walk_params` 35 | Core, extension |
| `ws_h1_tcp_server` | 312 / 222 | 19 | 3 | `start_session` 29, `handshake` 27 | Reference, support |
| `ws_h1_upgrade` | 302 / 225 | 22 | 9 | `validate_request` 32 | Public helper |
| `ws_h2_upgrade` | 230 / 158 | 16 | 6 | `validate_request` 33 | Public helper |
| `ws` | 96 / 48 | 5 | 7 | `accept` 32 | Public API |
| others (8 modules) | 24 to 63 each | | | | Behaviours, adapters, app |

Reading of the numbers:

- **`ws_frame`** is the largest module, but its responsibility is one:
  RFC 6455 bytes in and out. The 155 lines of `handle_frame` are
  clauses for each frame kind and fragmentation state. Primary problem:
  **documentation**. A short comment block before `handle_frame`
  listing the parser states would let you change one clause without
  reading all of them. No split recommended.
- **`ws_session`** holds three things: the state machine, message
  dispatch to the handler, and the deflate glue (`encode_out/3`,
  `init_deflate_state/3`, the `compressed` branch of
  `handle_message/3`, about 60 lines). Primary problem:
  **documentation** (the lifecycle above). Moving the deflate glue into
  `ws_deflate` would leave the session about the state machine only;
  worth considering after the docs, not before. It would touch
  `ws_session`, `ws_deflate`, `ws_deflate_tests` and `ws_client_SUITE`.
- **`ws_client` and `ws_h1_tcp_server`** each carry their own HTTP/1.1
  read loop with a handshake size cap (`read_response/4`,
  `read_request/5`). Primary problem: **module organisation**, minor.
  The duplication is small and the two directions differ; note it
  rather than merge it.
- **`ws`** exports `send/2`, `close/2,3` and `stop/1` without `-spec`;
  the generated API docs show them untyped. Primary problem:
  **documentation**.
- **`ws_app` / `ws_sup`** start an empty supervisor; sessions are not
  supervised (`ws:accept` uses `start/1` on purpose). See question 4.

## "If you want to..." guides for CONTRIBUTING.md

- **Add a transport** (an HTTP/2 or HTTP/3 stream, a test double): read
  `docs/concepts.md` on pull and push, implement `ws_transport`, copy
  `ws_transport_gen_tcp`, exercise it the way `ws_session_SUITE` drives
  `ws_session:start/1` directly.
- **Change how a frame is parsed or rejected**: `ws_frame`
  (`decode_header/4`, `handle_frame`), tests in `ws_frame_tests` and
  `ws_prop_tests`, then run Autobahn
  (`WS_RUN_AUTOBAHN=1 rebar3 ct --suite=test/ws_compliance_SUITE`).
  Run the `protocol-change-review` checks before a PR.
- **Change the session lifecycle or close handshake**: `ws_session`,
  read the lifecycle section of `docs/architecture.md` first, tests in
  `ws_session_SUITE` (the `early_*` and `*_in_ready_wait_*` cases show
  how to hold a session in `ready_wait`).
- **Add a handshake option**: `ws_h1_upgrade` or `ws_h2_upgrade`, the
  matching `_tests` module, then `ws_h1_tcp_server` and `ws_client` if
  the reference paths should expose it, then the option tables in
  `guide.md`.
- **Add a public option to `ws:accept/6` or `ws:connect/2`**: the
  `accept_opts()` type in `ws`, `start_opts()` in `ws_session`, the
  option table in `guide.md`; `ws_docs_snippets_SUITE` if you add a
  snippet.
- **Debug a connection end to end**: start from `ws_h1_tcp_server`
  `serve/3` (server) or `ws_client:connect/2` (client), then
  `ws_session` `open/3`. Tracing `ready_wait/3`, `open/3` and `closing/3` with `dbg` shows every
  event the state machine receives.

## Diagrams and examples that would help

- A state diagram of `ws_session` (`ready_wait`, `open`, `closing`)
  with the events each state serves, postpones or drops. Plain text in
  `architecture.md`, like the existing layer diagram.
- A sequence for the server upgrade: request, validate, 101, `ws:accept`
  (`start`, `controlling_process`, `activate`), first frame. It shows
  why `initial_data` and `activate` exist.
- An example push transport (a few lines, in `embedding.md`) next to
  the pull example, checked by the snippets suite.

## Questions for the maintainer

1. **F1, close codes.** Should `ws:close/3` validate the code and
   downgrade invalid ones to 1002, as the docs say, or should the docs
   change to say you must pass a valid code? Today an invalid code goes
   on the wire as is.
2. **F3, stop from `init/2`.** Which shape is the contract:
   `{stop, Reason}` (what the session handles and the test uses) or
   `{stop, Reason, State}` (what the callback type and the guide say)?
   Accepting both in `ws_session:init/1` would be the least breaking.
3. **H2/H3 transports in this repository.** The library ships gen_tcp
   and ssl transports only; the H2/H3 ones live in livery. Should the
   docs present push transports as a supported first-class case (they
   are, in practice), and should one reference push transport live in
   `test/`?
4. **The `ws` application.** `ws_sup` supervises nothing. Is it kept
   for a future connection supervisor, or only so that
   `application:ensure_all_started(ws)` works?
5. **Deflate on the server side.** `ws_h1_tcp_server` does not
   negotiate permessage-deflate. Is that intended for a reference
   server, or a gap?

## Suggested order

1. Fix F1 to F6 and the smaller inaccuracies (after your answers to
   questions 1 and 2). Small, and they make the current docs true.
   This is the only part that matters for the release.
2. Write `docs/concepts.md` and the lifecycle section; move "Mental
   model" out of `guide.md`.
3. Rewrite the transport section of `embedding.md`; add its snippets to
   `ws_docs_snippets_SUITE`.
4. Write `docs/architecture.md` and `CONTRIBUTING.md` with the guides
   above; trim the README.
5. Add `-spec` to the `ws` wrappers and the parser-state comment in
   `ws_frame`.
6. Later, and only if the docs leave it unclear: move the deflate glue
   out of `ws_session`.
