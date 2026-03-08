# Build Your Own Coding Agent in Gleam

A port of [ghuntley/how-to-build-a-coding-agent](https://github.com/ghuntley/how-to-build-a-coding-agent) from Go to Gleam. This is a step-by-step workshop that teaches you how AI coding assistants (Claude Code, Cursor, etc.) actually work under the hood — by building one from scratch.

The architecture is simpler than you'd expect: it's a loop, some tools, and a conversation list.

## What You'll Build

A fully functional AI coding agent that can:

- Chat with Claude
- Read files
- List directories
- Run shell commands
- Edit and create files
- Search code with pattern matching

## Architecture

```
User Input
    |
    v
[Chat Loop] --- reads stdin, sends to agent loop
    |
    v
[Agent Loop] --- calls Claude API
    |
    v
Claude Response
    |
    +--> Text? --> print it, return to chat loop
    |
    +--> Tool Use? --> execute tool, send result back
                       to Claude, repeat agent loop
```

The agent is two recursive loops:

- **Chat loop** (outer): the user-facing REPL. Reads input, kicks off the agent, waits for next input.
- **Agent loop** (inner): calls Claude, executes any tool requests, feeds results back. Repeats until Claude responds with text only.

Both loops are tail-recursive, running in constant stack space on the BEAM VM.

## Workshop Progression

Each step builds on the last. Follow the git history to see the incremental changes:

| Step | Commit | What You Learn |
|------|--------|----------------|
| 0 | `step 0: scaffold gleam project` | Project setup, dependencies |
| 1 | `step 1: basic chat with Claude` | Messages API, conversation as a list, tail recursion |
| 2 | `step 2: add read_file tool` | Tool definitions, JSON schema, the tool-use protocol, agent loop |
| 3 | `step 3: add list_files tool` | Tool system scales — just add a definition |
| 4 | `step 4: add bash tool` | Shell execution, Erlang FFI with open_port |
| 5 | `step 5: add edit_file tool` | String replacement, file creation, exactly-once matching |
| 6 | `step 6: add code_search tool` | Error semantics — "no results" vs actual errors |

## Key Concepts

### The Conversation is a List

Claude's API is stateless. Every call sends the entire conversation history. Your list IS the memory. We store it in reverse order (O(1) prepend) and reverse before sending to the API.

### Tools are Functions with Schemas

A tool is just:
- A **name** and **description** (so Claude knows when to use it)
- A **JSON Schema** (so Claude knows what arguments to pass)
- An **execute function** (what actually runs on your machine)

Claude never executes anything. It requests, your code executes, and you send results back.

### Errors Go Back to Claude

When a tool fails, the error message is sent back to Claude — not swallowed. Claude can then retry with different arguments or try an alternative approach. This self-correction is what makes agents robust.

## Gleam-Specific Design

This port makes several choices that differ from the Go original:

- **Sum types for messages**: `UserMessage | AssistantMessage | ToolResultMessage` instead of a struct with a role string — invalid states are unrepresentable
- **Tail recursion** instead of `for` loops — runs in constant stack space on the BEAM
- **Erlang FFI** for stdin, shell commands, and raw JSON handling — Gleam's ecosystem is young, so we bridge to Erlang where needed
- **No mutation** — conversation state is threaded through recursive calls

## Getting Started

### Prerequisites

- [Gleam](https://gleam.run/) 1.14+
- Erlang/OTP 27+ (via asdf, mise, or system install)
- An [Anthropic API key](https://console.anthropic.com/)

### Run It

```sh
export ANTHROPIC_API_KEY="sk-ant-..."
gleam run
```

### Try These Prompts

```
You: What files are in this project?
You: Read riddle.txt and tell me the answer
You: Create a Python script that prints the fibonacci sequence
You: Search for all function definitions in the source code
You: Run git log --oneline
```

## Project Structure

```
src/
  coding_agent.gleam      # Everything — types, tools, loops, API calls
  coding_agent_ffi.erl    # Erlang FFI for stdin, shell commands, JSON helpers
riddle.txt                # Sample file for testing
fizzbuzz.js               # Sample file for testing
```

## What's Next

Ideas for extending the agent:

- **System prompt** — give Claude context about its role and constraints
- **Streaming** — stream responses token-by-token
- **Permission system** — ask before running dangerous commands
- **Custom tools** — web scraper, API caller, database query
- **Conversation memory** — persist across sessions

## Credits

Based on the workshop by [Geoffrey Huntley](https://github.com/ghuntley/how-to-build-a-coding-agent). Ported to Gleam as a learning exercise.
