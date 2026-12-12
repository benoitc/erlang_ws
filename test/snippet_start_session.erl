%% @doc The `start_session/5' snippet from docs/embedding.md, "Starting
%% the session yourself", copied verbatim. Exercised by
%% `ws_docs_snippets_SUITE'.
-module(snippet_start_session).

-export([start_session/5]).

start_session(Transport, Handle, Role, Handler, HandlerOpts) ->
    {ok, Pid} = ws_session:start(#{transport    => Transport,
                                   handle       => Handle,
                                   role         => Role,
                                   handler      => Handler,
                                   handler_opts => HandlerOpts}),
    ok = Transport:controlling_process(Handle, Pid),
    ok = ws_session:activate(Pid),
    {ok, Pid}.
