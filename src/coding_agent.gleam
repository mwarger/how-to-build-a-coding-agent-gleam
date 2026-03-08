import envoy
import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/httpc
import gleam/io
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import simplifile

// --- Types ---

/// A tool result to send back to Claude.
pub type ToolResult {
  ToolResult(tool_use_id: String, content: String, is_error: Bool)
}

/// A message in the conversation.
pub type Message {
  UserMessage(content: String)
  AssistantMessage(content: List(ContentBlock))
  ToolResultMessage(results: List(ToolResult))
}

/// A content block in Claude's response.
pub type ContentBlock {
  TextBlock(text: String)
  ToolUseBlock(id: String, name: String, input: String)
}

/// A tool that Claude can request to use.
pub type ToolDefinition {
  ToolDefinition(
    name: String,
    description: String,
    input_schema: json.Json,
    execute: fn(String) -> Result(String, String),
  )
}

/// Claude's response from the Messages API.
pub type ApiResponse {
  ApiResponse(content: List(ContentBlock), stop_reason: String)
}

// --- JSON Serialization ---

fn message_to_json(message: Message) -> json.Json {
  case message {
    UserMessage(content) ->
      json.object([
        #("role", json.string("user")),
        #("content", json.string(content)),
      ])

    AssistantMessage(blocks) ->
      json.object([
        #("role", json.string("assistant")),
        #(
          "content",
          json.array(blocks, fn(block) {
            case block {
              TextBlock(text) ->
                json.object([
                  #("type", json.string("text")),
                  #("text", json.string(text)),
                ])
              ToolUseBlock(id, name, input) ->
                json.object([
                  #("type", json.string("tool_use")),
                  #("id", json.string(id)),
                  #("name", json.string(name)),
                  #("input", raw_json(input)),
                ])
            }
          }),
        ),
      ])

    ToolResultMessage(results) ->
      json.object([
        #("role", json.string("user")),
        #(
          "content",
          json.array(results, fn(r) {
            json.object([
              #("type", json.string("tool_result")),
              #("tool_use_id", json.string(r.tool_use_id)),
              #("content", json.string(r.content)),
              #("is_error", json.bool(r.is_error)),
            ])
          }),
        ),
      ])
  }
}

// --- FFI ---

/// Read a line from stdin. Returns Ok(String) or Error(Nil) on EOF.
@external(erlang, "coding_agent_ffi", "get_line")
fn get_line(prompt: String) -> Result(String, Nil)

/// Encode a Dynamic value back to a JSON string.
@external(erlang, "coding_agent_ffi", "json_encode")
fn dynamic_to_json_string(value: decode.Dynamic) -> String

/// Treat a pre-encoded JSON string as a Json value (no re-encoding).
@external(erlang, "coding_agent_ffi", "raw_json")
fn raw_json(value: String) -> json.Json

/// Run a shell command. Returns Ok(output) or Error(output) on non-zero exit.
@external(erlang, "coding_agent_ffi", "run_command")
fn run_command(command: String) -> Result(String, String)

// --- Main ---

pub fn main() -> Nil {
  // Get the API key from the environment
  let api_key = case envoy.get("ANTHROPIC_API_KEY") {
    Ok(key) -> key
    Error(_) -> {
      io.println("Error: ANTHROPIC_API_KEY environment variable not set")
      panic as "ANTHROPIC_API_KEY not set"
    }
  }

  let tools = [
    read_file_tool(),
    list_files_tool(),
    bash_tool(),
    edit_file_tool(),
    code_search_tool(),
  ]

  io.println("Chat with Claude (use 'ctrl-c' to quit)")

  // Start the chat loop with an empty conversation
  chat_loop(api_key, tools, [])
}

// --- Chat Loop ---

/// The outer loop: reads user input, kicks off agent processing.
fn chat_loop(
  api_key: String,
  tools: List(ToolDefinition),
  conversation: List(Message),
) -> Nil {
  io.print("\u{001b}[94mYou\u{001b}[0m: ")
  case get_line("") {
    Ok(input) -> {
      let user_input = string.trim(input)
      case user_input {
        "" -> chat_loop(api_key, tools, conversation)
        _ -> {
          let conversation = [UserMessage(user_input), ..conversation]
          case agent_loop(api_key, tools, conversation) {
            Ok(conversation) -> chat_loop(api_key, tools, conversation)
            Error(err) -> {
              io.println("Error: " <> err)
              Nil
            }
          }
        }
      }
    }
    Error(_) -> {
      io.println("\nGoodbye!")
      Nil
    }
  }
}

/// The inner loop: calls Claude, processes tool use, repeats until done.
fn agent_loop(
  api_key: String,
  tools: List(ToolDefinition),
  conversation: List(Message),
) -> Result(List(Message), String) {
  use response <- result.try(run_inference(api_key, tools, conversation))

  // Print any text blocks
  let assistant_text = extract_text(response)
  case assistant_text {
    "" -> Nil
    text -> io.println("\u{001b}[93mClaude\u{001b}[0m: " <> text)
  }

  // Add assistant response to conversation
  let conversation = [AssistantMessage(response.content), ..conversation]

  // Check if Claude wants to use tools
  case response.stop_reason {
    "tool_use" -> {
      // Execute all tool calls and collect results
      let tool_results = execute_tool_calls(response.content, tools)

      // Print tool activity
      list.each(tool_results, fn(r) {
        case r.is_error {
          True -> io.println("\u{001b}[91mtool error\u{001b}[0m: " <> r.content)
          False ->
            io.println(
              "\u{001b}[92mtool result\u{001b}[0m: "
              <> string.slice(r.content, 0, 200),
            )
        }
      })

      // Add tool results to conversation and loop again
      let conversation = [ToolResultMessage(tool_results), ..conversation]
      agent_loop(api_key, tools, conversation)
    }
    // "end_turn" or anything else — we're done
    _ -> Ok(conversation)
  }
}

// --- Tools ---

fn read_file_tool() -> ToolDefinition {
  ToolDefinition(
    name: "read_file",
    description: "Read the contents of a given relative file path. Use this when you want to see what's inside a file. Do not use this with directory names.",
    input_schema: json.object([
      #("type", json.string("object")),
      #(
        "properties",
        json.object([
          #(
            "path",
            json.object([
              #("type", json.string("string")),
              #(
                "description",
                json.string(
                  "The relative path of a file in the working directory.",
                ),
              ),
            ]),
          ),
        ]),
      ),
      #("required", json.array(["path"], json.string)),
    ]),
    execute: fn(input) {
      let path_decoder = {
        use path <- decode.field("path", decode.string)
        decode.success(path)
      }

      use path <- result.try(
        json.parse(input, path_decoder)
        |> result.map_error(fn(_) {
          "Failed to decode path from input: " <> input
        }),
      )

      simplifile.read(path)
      |> result.map_error(fn(_) { "Failed to read file: " <> path })
    },
  )
}

fn list_files_tool() -> ToolDefinition {
  ToolDefinition(
    name: "list_files",
    description: "List files and directories at a given path. If no path is provided, lists files in the current directory.",
    input_schema: json.object([
      #("type", json.string("object")),
      #(
        "properties",
        json.object([
          #(
            "path",
            json.object([
              #("type", json.string("string")),
              #(
                "description",
                json.string(
                  "Optional relative path to list files from. Defaults to current directory if not provided.",
                ),
              ),
            ]),
          ),
        ]),
      ),
    ]),
    execute: fn(input) {
      let path_decoder = {
        use path <- decode.field("path", decode.string)
        decode.success(path)
      }

      // Default to current directory if path is missing
      let path = case json.parse(input, path_decoder) {
        Ok(p) -> p
        Error(_) -> "."
      }

      simplifile.read_directory(path)
      |> result.map(fn(files) { string.join(files, "\n") })
      |> result.map_error(fn(_) { "Failed to list directory: " <> path })
    },
  )
}

fn bash_tool() -> ToolDefinition {
  ToolDefinition(
    name: "bash",
    description: "Execute a bash command and return its output. Use this to run shell commands, check system state, run tests, or perform any terminal operation.",
    input_schema: json.object([
      #("type", json.string("object")),
      #(
        "properties",
        json.object([
          #(
            "command",
            json.object([
              #("type", json.string("string")),
              #("description", json.string("The bash command to execute.")),
            ]),
          ),
        ]),
      ),
      #("required", json.array(["command"], json.string)),
    ]),
    execute: fn(input) {
      let command_decoder = {
        use command <- decode.field("command", decode.string)
        decode.success(command)
      }

      use command <- result.try(
        json.parse(input, command_decoder)
        |> result.map_error(fn(_) {
          "Failed to decode command from input: " <> input
        }),
      )

      run_command(command)
    },
  )
}

fn edit_file_tool() -> ToolDefinition {
  ToolDefinition(
    name: "edit_file",
    description: "Make edits to a text file. Replaces 'old_str' with 'new_str' in the given file. 'old_str' must match exactly once. If the file doesn't exist and old_str is empty, creates the file with new_str.",
    input_schema: json.object([
      #("type", json.string("object")),
      #(
        "properties",
        json.object([
          #(
            "path",
            json.object([
              #("type", json.string("string")),
              #("description", json.string("The path to the file.")),
            ]),
          ),
          #(
            "old_str",
            json.object([
              #("type", json.string("string")),
              #(
                "description",
                json.string(
                  "Text to search for — must match exactly once in the file.",
                ),
              ),
            ]),
          ),
          #(
            "new_str",
            json.object([
              #("type", json.string("string")),
              #("description", json.string("Text to replace old_str with.")),
            ]),
          ),
        ]),
      ),
      #("required", json.array(["path", "old_str", "new_str"], json.string)),
    ]),
    execute: fn(input) {
      let decoder = {
        use path <- decode.field("path", decode.string)
        use old_str <- decode.field("old_str", decode.string)
        use new_str <- decode.field("new_str", decode.string)
        decode.success(#(path, old_str, new_str))
      }

      use #(path, old_str, new_str) <- result.try(
        json.parse(input, decoder)
        |> result.map_error(fn(_) { "Failed to decode input: " <> input }),
      )

      case old_str, simplifile.read(path) {
        "", Error(_) ->
          simplifile.write(path, new_str)
          |> result.map(fn(_) { "File created successfully" })
          |> result.map_error(fn(_) { "Failed to create file: " <> path })
        "", Ok(contents) ->
          simplifile.write(path, contents <> new_str)
          |> result.map(fn(_) { "File updated successfully (appended)" })
          |> result.map_error(fn(_) { "Failed to write file: " <> path })
        _, Ok(contents) -> {
          let count = list.length(string.split(contents, old_str)) - 1
          case count {
            1 -> {
              let new_contents = string.replace(contents, old_str, new_str)
              simplifile.write(path, new_contents)
              |> result.map(fn(_) { "File updated successfully" })
              |> result.map_error(fn(_) { "Failed to write file: " <> path })
            }
            _ ->
              Error(
                "old_str found "
                <> string.inspect(count)
                <> " times, must match exactly once",
              )
          }
        }
        _, Error(_) -> Error("File not found: " <> path)
      }
    },
  )
}

fn escape_single_quotes(s: String) -> String {
  string.replace(s, "'", "'\\''")
}

fn code_search_tool() -> ToolDefinition {
  ToolDefinition(
    name: "code_search",
    description: "Search for a pattern in files using grep. Returns matching lines with file paths and line numbers. Use this to find function definitions, variable usage, or any text pattern in the codebase.",
    input_schema: json.object([
      #("type", json.string("object")),
      #(
        "properties",
        json.object([
          #(
            "pattern",
            json.object([
              #("type", json.string("string")),
              #(
                "description",
                json.string("The search pattern or regex to look for."),
              ),
            ]),
          ),
          #(
            "path",
            json.object([
              #("type", json.string("string")),
              #(
                "description",
                json.string(
                  "Optional path to search in. Defaults to current directory.",
                ),
              ),
            ]),
          ),
        ]),
      ),
      #("required", json.array(["pattern"], json.string)),
    ]),
    execute: fn(input) {
      let pattern_decoder = {
        use pattern <- decode.field("pattern", decode.string)
        decode.success(pattern)
      }

      let path_decoder = {
        use path <- decode.field("path", decode.string)
        decode.success(path)
      }

      use pattern <- result.try(
        json.parse(input, pattern_decoder)
        |> result.map_error(fn(_) { "Failed to decode input: " <> input }),
      )

      let path = case json.parse(input, path_decoder) {
        Ok(p) -> p
        Error(_) -> "."
      }

      case
        run_command(
          "grep -rn -- '"
          <> escape_single_quotes(pattern)
          <> "' '"
          <> escape_single_quotes(path)
          <> "'",
        )
      {
        Ok(output) -> Ok(output)
        Error(output) -> {
          case output {
            "" -> Ok("No matches found")
            _ -> Ok(output)
          }
        }
      }
    },
  )
}

// --- Tool Execution ---

/// Find all tool_use blocks in a response and execute the matching tools.
fn execute_tool_calls(
  content: List(ContentBlock),
  tools: List(ToolDefinition),
) -> List(ToolResult) {
  content
  |> list.filter_map(fn(block) {
    case block {
      ToolUseBlock(id, name, input) -> {
        io.println(
          "\u{001b}[96mtool\u{001b}[0m: " <> name <> "(" <> input <> ")",
        )

        // Find the tool by name
        let result = case list.find(tools, fn(t) { t.name == name }) {
          Ok(tool) -> tool.execute(input)
          Error(_) -> Error("tool '" <> name <> "' not found")
        }

        // Convert to ToolResult
        let tool_result = case result {
          Ok(output) -> ToolResult(id, output, False)
          Error(err) -> ToolResult(id, err, True)
        }

        Ok(tool_result)
      }
      _ -> Error(Nil)
    }
  })
}

// --- API Call ---

/// Send the conversation to Claude's Messages API and get a response.
fn run_inference(
  api_key: String,
  tools: List(ToolDefinition),
  conversation: List(Message),
) -> Result(ApiResponse, String) {
  // Build the request body as JSON
  let body =
    json.object([
      #("model", json.string("claude-sonnet-4-20250514")),
      #("max_tokens", json.int(4096)),
      #("messages", json.array(list.reverse(conversation), message_to_json)),
      #(
        "tools",
        json.array(tools, fn(tool) {
          json.object([
            #("name", json.string(tool.name)),
            #("description", json.string(tool.description)),
            #("input_schema", tool.input_schema),
          ])
        }),
      ),
    ])
    |> json.to_string

  // Build the HTTP request
  let assert Ok(base_req) = request.to("https://api.anthropic.com/v1/messages")

  let req =
    base_req
    |> request.set_method(http.Post)
    |> request.set_body(body)
    |> request.set_header("content-type", "application/json")
    |> request.set_header("x-api-key", api_key)
    |> request.set_header("anthropic-version", "2023-06-01")

  // Send the request
  case httpc.send(req) {
    Ok(resp) -> {
      case resp.status {
        200 -> parse_response(resp.body)
        status ->
          Error(
            "API returned status "
            <> string.inspect(status)
            <> ": "
            <> resp.body,
          )
      }
    }
    Error(_) -> Error("HTTP request failed")
  }
}

// --- Response Parsing ---

/// Parse Claude's JSON response into our ApiResponse type.
fn parse_response(body: String) -> Result(ApiResponse, String) {
  let content_block_decoder = {
    use variant <- decode.field("type", decode.string)
    case variant {
      "text" -> {
        use text <- decode.field("text", decode.string)
        decode.success(TextBlock(text))
      }
      "tool_use" -> {
        use id <- decode.field("id", decode.string)
        use name <- decode.field("name", decode.string)
        use input <- decode.field("input", decode.dynamic)
        decode.success(ToolUseBlock(id, name, dynamic_to_json_string(input)))
      }
      _ -> decode.success(TextBlock(""))
    }
  }

  let response_decoder = {
    use content <- decode.field("content", decode.list(content_block_decoder))
    use stop_reason <- decode.field("stop_reason", decode.string)
    decode.success(ApiResponse(content, stop_reason))
  }

  json.parse(body, response_decoder)
  |> result.map_error(fn(_) { "Failed to parse API response: " <> body })
}

/// Extract all text content from a response into a single string.
fn extract_text(response: ApiResponse) -> String {
  response.content
  |> list.filter_map(fn(block) {
    case block {
      TextBlock("") -> Error(Nil)
      TextBlock(text) -> Ok(text)
      ToolUseBlock(_, _, _) -> Error(Nil)
    }
  })
  |> string.join("\n")
}
