import envoy
import gleam/http
import gleam/http/request
import gleam/httpc
import gleam/io
import gleam/json
import gleam/list
import gleam/dynamic/decode
import gleam/result
import gleam/string

// --- Types ---

/// The role of a message sender. The API expects "user" or "assistant".
pub type Role {
  User
  Assistant
}

fn role_to_string(role: Role) -> String {
  case role {
    User -> "user"
    Assistant -> "assistant"
  }
}

/// A message in the conversation.
pub type Message {
  Message(role: Role, content: String)
}

/// A content block in Claude's response.
pub type ContentBlock {
  TextBlock(text: String)
}

/// Claude's response from the Messages API.
pub type ApiResponse {
  ApiResponse(content: List(ContentBlock))
}

// --- FFI ---

/// Read a line from stdin. Returns Ok(String) or Error(Nil) on EOF.
@external(erlang, "coding_agent_ffi", "get_line")
fn get_line(prompt: String) -> Result(String, Nil)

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

  io.println("Chat with Claude (use 'ctrl-c' to quit)")

  // Start the chat loop with an empty conversation
  chat_loop(api_key, [])
}

// --- Chat Loop ---

/// The main event loop. This is the "heartbeat" of the agent.
/// It reads user input, sends the conversation to Claude, and repeats.
fn chat_loop(api_key: String, conversation: List(Message)) -> Nil {
  // Print prompt and read user input
  io.print("\u{001b}[94mYou\u{001b}[0m: ")
  case get_line("") {
    Ok(input) -> {
      let user_input = string.trim(input)

      // Skip empty messages
      case user_input {
        "" -> chat_loop(api_key, conversation)
        _ -> {
          // Add user message to conversation
          let conversation =
            list.append(conversation, [Message(User, user_input)])

          // Send to Claude and get response
          case run_inference(api_key, conversation) {
            Ok(response) -> {
              // Extract text from response and display it
              let assistant_text = extract_text(response)
              io.println("\u{001b}[93mClaude\u{001b}[0m: " <> assistant_text)

              // Add assistant response to conversation and continue
              let conversation =
                list.append(conversation, [
                  Message(Assistant, assistant_text),
                ])
              chat_loop(api_key, conversation)
            }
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

// --- API Call ---

/// Send the conversation to Claude's Messages API and get a response.
fn run_inference(
  api_key: String,
  conversation: List(Message),
) -> Result(ApiResponse, String) {
  // Build the request body as JSON
  let body =
    json.object([
      #("model", json.string("claude-sonnet-4-20250514")),
      #("max_tokens", json.int(1024)),
      #(
        "messages",
        json.array(conversation, fn(msg) {
          json.object([
            #("role", json.string(role_to_string(msg.role))),
            #("content", json.string(msg.content)),
          ])
        }),
      ),
    ])
    |> json.to_string

  // Build the HTTP request
  let assert Ok(base_req) =
    request.to("https://api.anthropic.com/v1/messages")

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
    use text <- decode.field("text", decode.string)
    decode.success(TextBlock(text))
  }

  let response_decoder = {
    use content <- decode.field("content", decode.list(content_block_decoder))
    decode.success(ApiResponse(content))
  }

  json.parse(body, response_decoder)
  |> result.map_error(fn(_) { "Failed to parse API response: " <> body })
}

/// Extract all text content from a response into a single string.
fn extract_text(response: ApiResponse) -> String {
  response.content
  |> list.map(fn(block) {
    case block {
      TextBlock(text) -> text
    }
  })
  |> string.join("\n")
}
