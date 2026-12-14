%% @doc The push transport from docs/embedding.md, "A push transport",
%% copied verbatim (only the module name differs). Exercised by
%% `ws_docs_snippets_SUITE'.
-module(snippet_pipe_transport).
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
