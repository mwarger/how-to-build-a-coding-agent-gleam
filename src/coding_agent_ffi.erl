-module(coding_agent_ffi).
-export([get_line/1, json_encode/1, raw_json/1, run_command/1]).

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

%% Run a shell command and capture stdout+stderr combined.
%% Returns {ok, Output} on success, {error, Output} on non-zero exit.
run_command(Command) ->
    Port = open_port({spawn, binary_to_list(Command)},
                     [stream, exit_status, binary, stderr_to_stdout]),
    collect_output(Port, []).

collect_output(Port, Acc) ->
    receive
        {Port, {data, Data}} ->
            collect_output(Port, [Data | Acc]);
        {Port, {exit_status, 0}} ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {Port, {exit_status, _Code}} ->
            {error, iolist_to_binary(lists:reverse(Acc))}
    after 30000 ->
        port_close(Port),
        {error, <<"Command timed out after 30 seconds">>}
    end.
