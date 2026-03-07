-module(coding_agent_ffi).
-export([get_line/1, json_encode/1, raw_json/1]).

get_line(Prompt) ->
    case io:get_line(Prompt) of
        eof -> {error, nil};
        {error, _} -> {error, nil};
        Data -> {ok, string:trim(Data, trailing, "\n")}
    end.

%% Encode an arbitrary Erlang term back to a JSON string.
%% Used to capture the raw "input" field from Claude's tool_use blocks.
json_encode(Term) ->
    iolist_to_binary(json:encode(Term)).

%% Treat a pre-encoded JSON string as a raw Json value.
%% This avoids double-encoding when we already have valid JSON.
raw_json(Bin) when is_binary(Bin) -> Bin.
