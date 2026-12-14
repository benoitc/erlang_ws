%% @doc The `upgrade_with_deflate/3' snippet from docs/embedding.md,
%% "Compression (permessage-deflate)", copied verbatim, with the
%% `format_101/1' helper from the HTTP/1.1 snippet above it. Exercised
%% by `ws_docs_snippets_SUITE'.
-module(snippet_deflate_upgrade).

-export([upgrade_with_deflate/3]).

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

format_101(Hdrs) ->
    [<<"HTTP/1.1 101 Switching Protocols\r\n">>,
     [[N, <<": ">>, V, <<"\r\n">>] || {N, V} <- Hdrs],
     <<"\r\n">>].
