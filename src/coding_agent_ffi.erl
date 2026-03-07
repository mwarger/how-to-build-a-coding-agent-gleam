-module(coding_agent_ffi).
-export([get_line/1]).

get_line(Prompt) ->
    case io:get_line(Prompt) of
        eof -> {error, nil};
        {error, _} -> {error, nil};
        Data -> {ok, string:trim(Data, trailing, "\n")}
    end.
