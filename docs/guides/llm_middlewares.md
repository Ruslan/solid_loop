# LLM Middlewares Architecture in SolidLoop

## 1. Middleware Principles

In `SolidLoop`, the generation of LLM responses (the `LlmCompletionJob` class) is built upon the classic **Chain of Responsibility (Middleware)** pattern, widely used in Rack (Ruby) or Express.js (Node).

**Why is this needed?**
Instead of having one massive, monolithic `perform` method, the logic is broken down into isolated layers (Middlewares). Each layer is responsible for exactly one specific task (e.g., error handling, payload building, network requests).

### The Middleware Stack (Layered View)

`SolidLoop` processes LLM interactions through a robust, layered stack:

```text
┌──────────────────────────────────────────────────────────┐
│ 1. ErrorHandling (Guard)                                 │ ← Catch-all for stability
├──────────────────────────────────────────────────────────┤
│ 2. AgentInitialization (Context)                         │ ← Agent logic & MCP setup
├──────────────────────────────────────────────────────────┤
│ 3. MessageBuilding (Assembler)                           │ ← DB to OpenAI-style payload
├──────────────────────────────────────────────────────────┤
│ 4. EventLogging (Auditor)                                │ ← Full persistence of logs
├──────────────────────────────────────────────────────────┤
│ 5. NetworkCalling (Orchestrator)                         │ ← Orchestrates LLM Adapters
│    │                                                     │
│    │   ┌─────────────────────────────────────────────┐   │
│    └───┤ Adapter: Native (The Default Engine)        ├───┘
│        │ - Clean Faraday Transport                   │
│        │ - Raw Wire Logging                          │
│        │ - Shopify EventStreamParser (SSE)           │
│        └─────────────────────────────────────────────┘
├──────────────────────────────────────────────────────────┤
│ 6. ResponseParsing (Finalizer)                           │ ← Final DB commit & metrics
└──────────────────────────────────────────────────────────┘
```

**How it works:**
- Middlewares are arranged in a strict **chain (Pipeline)**.
- They pass a shared state object to each other — the **`Context`** (`SolidLoop::Pipeline::Context`).
- There are two phases of data flow:
  - **"Downstream" (Request phase):** Execution flows top-to-bottom. A layer prepares data (e.g., formats messages) and passes control to the next layer (`@app.call(env)`).
  - **"Upstream" (Response phase):** Execution returns bottom-to-top. A layer receives the response from nested layers (e.g., the HTTP network response) and can modify it or save results to the database.
- Any layer can halt the chain simply by not calling `@app.call(env)` (for example, if a rate limit is hit or the loop was cancelled by the user).

**Extensibility (Custom Middlewares):**
Host applications can inject their own custom layers into this chain without modifying the core gem's source code.

There are two levels of customization:
- **Global:** configure `config.llm_middlewares` in the SolidLoop initializer using the `Pipeline::Builder` DSL (`insert_before`, `insert_after`, `use`, `replace`, `delete`).
- **Per-agent:** implement `configure_llm_middlewares(builder)` on your agent instance. This runs for each `LlmCompletionJob`, after the default stack is copied into a fresh builder and before the pipeline executes.

For example, suppose you want to inject a custom `SummarizationMiddleware` that compresses older messages to save tokens before sending the payload to the LLM:

```ruby
# config/initializers/solid_loop.rb
SolidLoop.configure do |config|
  config.llm_middlewares.insert_after(SolidLoop::Middlewares::AgentInitialization, SummarizationMiddleware)
end

# app/services/summarization_middleware.rb
class SummarizationMiddleware
  def initialize(app)
    @app = app
  end

  def call(env)
    # REQUEST PHASE: We can intercept and modify the state BEFORE the payload is built.
    # For example, let's keep only the last 10 messages if there are too many.
    if env.loop.messages.count > 10
      # Abstract summarization logic:
      # env.loop.messages = CustomSummarizer.compress(env.loop.messages)
      Rails.logger.info "SummarizationMiddleware: Compressed context for loop #{env.loop.id}"
    end

    # Pass control down the chain (to MessageBuilding, NetworkCalling, etc.)
    @app.call(env)

    # RESPONSE PHASE: Execution returns here after the LLM responds.
    # (Optional: do something with env.response if needed)
  end
end
```

Another example is **Domain Object Rewriting**. Some legacy or local models return tool calls as raw `<tool_call>` XML tags in the text `content` rather than a standard JSON array. `SolidLoop` ships with a built-in (but disabled by default) `ToolCallXmlParser` middleware.

It should be inserted **before** `ResponseParsing` in the builder. That way it wraps `ResponseParsing`, lets the core parser create the assistant message first, and then runs on the response path to inspect `env.assistant_message`, extract XML tool calls, and create the `tool_calls` records in the database.

If a specific agent always needs this legacy behavior, prefer the per-agent hook:

```ruby
# app/agents/my_agent.rb
class MyAgent < SolidLoop::Base
  def configure_llm_middlewares(builder)
    builder.insert_before(
      SolidLoop::Middlewares::ResponseParsing,
      SolidLoop::Middlewares::ToolCallXmlParser
    )
  end
end
```

If every loop for an application needs the same behavior, configure it globally instead:

```ruby
# config/initializers/solid_loop.rb
SolidLoop.configure do |config|
  config.llm_middlewares.insert_before(
    SolidLoop::Middlewares::ResponseParsing,
    SolidLoop::Middlewares::ToolCallXmlParser
  )
end
```

The core `ResponseParsing` layer never needs to know XML was involved, and the legacy compatibility stays isolated to a dedicated middleware.

---

## 2. Default LLM Middlewares Stack

When `LlmCompletionJob` is executed, the following layers run in strict order by default:

### 1. `ErrorHandling`
* **What it does:** Wraps the entire context-gathering and networking process in a `begin/rescue` block.
* **Request Phase:** Simply passes control down the chain.
* **Response Phase:** Catches any exceptions (`StandardError`) thrown by deeper layers. It logs the error with a backtrace and correctly transitions the `SolidLoop::Loop` and its `SolidLoop::Message` to a `failed` status. An exception is `CancellationError`, which quietly stops the thread and marks the status as `success`.

### 2. `AgentInitialization`
* **What it does:** Prepares the AI Agent instance and initializes connections with the MCP servers assigned to the current loop.
* **Request Phase:**
  1. Reads the agent class name from the DB and instantiates it.
  2. Runs `McpSessionInitializer` to establish connections (TCP/IP or stdio) with all tools before building the formatted text block or JSON structure of the prompts.

### 3. `MessageBuilding`
* **What it does:** Prepares the data payload for the LLM provider.
* **Request Phase:**
  1. Retrieves all previous `Loop.messages` from the DB.
  2. Formats them into an array of JSON hashes (`[{role: "user", content: "..."}]`).
  3. Attaches reasoning data from previous turns as internal keys (`_sl_reasoning`, `_sl_signature`) — the adapter will apply the configured `reasoning_strategies` and remove these keys before sending.
  4. Forms the final `payload` hash that will be sent via HTTP.

### 4. `EventLogging`
* **What it does:** Responsible for logging requests and responses for debugging purposes (saves records to the `SolidLoop::Event` table).
* **Request Phase:** Creates an `Event` record in the database with a draft of the request (URL, Headers, assembled Payload). Records the start time.
* **Response Phase:** Updates the created `Event`, writing the received JSON network response, raw stream chunks (if applicable), and total execution duration.

### 5. `NetworkCalling` & The Adapter Layer
* **What it does:** The orchestrator of network communication. It doesn't perform HTTP calls directly but delegates them to an **Adapter** (e.g., `SolidLoop::Adapters::Native`).
* **Request Phase:** 
  1. Instantiates `SolidLoop::Adapters::Native` (the only built-in adapter).
  2. If **Streaming** is enabled, it creates a `SolidLoop::Message` in the DB and subscribes to the adapter's chunk callbacks to deliver incremental content in real-time.
  3. Executes the adapter's `call` method.
* **Adapter (Native):** The built-in engine that uses **Faraday** for transport and provides raw wire logs. It integrates **Shopify's `event_stream_parser`** for SSE streaming.
* **Response Phase:** Captures the response, duration, and logs (merged back into `env.log_buffer`) from the adapter and saves them into the `Context`.

### 6. `ResponseParsing`
* **What it does:** Parses the network result and saves the assistant's message to the database. **Operates exclusively on the return path (Response Phase).**
* **Response Phase:**
  1. Reads `Context.response` or the aggregator's result.
  2. Extracts the response text (`content`) and separates reasoning blocks (`reasoning_content`, `thought`).
  3. Parses tool calls (`tool_calls`) from the normalized response data.
  4. Extracts meta-token statistics (`usage`) using **`SolidLoop::LlmMetrics`** (calculating TTFT, TPS, and duration).
  5. Saves (or updates) the final `SolidLoop::Message` record with the `assistant` role in the database.
  6. If the LLM invoked tools, this layer enqueues `SolidLoop::ToolExecutionJob` jobs. If no tools were called, it marks the `Loop` as `completed`.

---

## 3. Real-World Recipes

### Recipe: Provider Payload Transformation (MCP tool names with `/`)

**The problem.** MCP tools are named with `/` by protocol convention: `files/write_file`, `search/get_results`. OpenAI rejects these with a 400 error — it validates function names against `^[a-zA-Z0-9_-]+$`. The MCP server can't be changed, and forking the gem to patch it is not an option.

**The solution.** Two middlewares in a symmetric pair: one encodes before the request, one decodes after.

```
[payload: files/write_file]
        ↓
  ToolNameEncoder   →  files__write_file   (insert_before NetworkCalling)
        ↓
  NetworkCalling    →  OpenAI sees a valid name
        ↓
  ToolNameDecoder   →  files/write_file    (insert_after NetworkCalling)
        ↓
  ResponseParsing   →  original name saved to DB, MCP routing works correctly
```

**Key detail:** the encoder must patch two places in the payload, not just the tool list:
1. `tools[].function.name` — the tool definitions sent to the LLM
2. `messages[].tool_calls[].function.name` — the conversation history, because OpenAI validates past tool_call names in the context window too

The decoder only touches `env.normalized_data` (the LLM response) — exactly what needs to be restored before `ResponseParsing` writes to the database.

```ruby
# app/services/solid_loop/middlewares/tool_name_encoder.rb
module SolidLoop
  module Middlewares
    class ToolNameEncoder
      def initialize(app) = @app = app

      def call(env)
        if env.payload
          encode_tools!(env.payload)
          encode_messages!(env.payload)
        end
        @app.call(env)
      end

      private

      def encode(name) = name.to_s.gsub("/", "__")

      def encode_tools!(payload)
        return unless payload[:tools]
        payload[:tools] = payload[:tools].map do |tool|
          next tool unless tool.dig(:function, :name)
          tool.merge(function: tool[:function].merge(name: encode(tool[:function][:name])))
        end
      end

      def encode_messages!(payload)
        return unless payload[:messages]
        payload[:messages] = payload[:messages].map do |msg|
          msg = msg.dup
          if msg[:tool_calls]
            msg[:tool_calls] = msg[:tool_calls].map do |tc|
              next tc unless tc.dig(:function, :name)
              tc.merge(function: tc[:function].merge(name: encode(tc.dig(:function, :name))))
            end
          end
          msg[:name] = encode(msg[:name]) if msg[:name]
          msg
        end
      end
    end
  end
end
```

```ruby
# app/services/solid_loop/middlewares/tool_name_decoder.rb
module SolidLoop
  module Middlewares
    class ToolNameDecoder
      def initialize(app) = @app = app

      def call(env)
        decode_normalized_data!(env)
        @app.call(env)
      end

      private

      def decode(name) = name.to_s.gsub("__", "/")

      def decode_normalized_data!(env)
        return unless env.normalized_data&.dig(:tool_calls)
        env.normalized_data[:tool_calls].each do |tc|
          next unless tc.dig("function", "name")
          tc["function"]["name"] = decode(tc["function"]["name"])
        end
      end
    end
  end
end
```

```ruby
# config/initializers/solid_loop.rb
SolidLoop.configure do |config|
  config.llm_middlewares.insert_before(SolidLoop::Middlewares::NetworkCalling,
                                       SolidLoop::Middlewares::ToolNameEncoder)
  config.llm_middlewares.insert_after(SolidLoop::Middlewares::NetworkCalling,
                                       SolidLoop::Middlewares::ToolNameDecoder)
end
```

**The takeaway.** Provider-specific constraints are a moving target. The middleware pipeline lets you adapt to them in your application code, without forking the gem, without modifying the MCP server, and without leaking provider quirks into your agent logic. The fix is a small, self-contained middleware pair.

---

### General pattern: symmetric encoder/decoder around `NetworkCalling`

Any transformation that must be invisible to the LLM provider but transparent to the rest of the system follows this shape:

```
insert_before(NetworkCalling) → encode / normalize / adapt
insert_after(NetworkCalling)  → decode / restore / revert
```

Examples where this applies:
- Tool name character restrictions (shown above)
- Payload size limits: compress large tool results before sending, decompress in response phase
- Provider-specific authentication headers injected per-request
- Request signing for self-hosted models behind an API gateway
