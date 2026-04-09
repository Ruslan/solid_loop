# Tools Middlewares Architecture in SolidLoop

## 1. Middleware Principles

The execution of agent-side tools (`ToolExecutionJob`) in `SolidLoop` also utilizes the **Chain of Responsibility (Middleware)** pattern to encapsulate functionality and provide extensibility.

**Why is this needed?**
Monolithic background jobs are notoriously difficult to maintain:
1. Tool execution might involve invoking **Ruby methods** within the same codebase or making remote calls to **MCP (Model Context Protocol) servers**. Middlewares neatly separate these responsibilities.
2. The logic for saving telemetry Events, calculating elapsed duration, and creating the new `tool` message in the loop must be reusable and isolated.

**How it works:**
- Execution begins by initializing a shared `SolidLoop::Pipeline::ToolContext` containing the `tool_call_id`.
- Middlewares are executed sequentially through an array (`Pipeline.new(middlewares).call(context)`).
- The stack guarantees that even if a tool throws an error within Ruby code or an MCP server is unreachable (Connection Timeout), the system gracefully logs the error, updates `is_success: false`, and transitions the conversational loop to the `failed` state without crashing the ActiveJob thread.

**Extensibility (Custom Middlewares):**
Unlike the LLM pipeline, which applies globally, tool execution configuration is delegated to the **specific Agent class**.
An Agent can declare a `configure_tool_middlewares` method and explicitly insert custom layers into the framework's baseline stack using the `Pipeline::Builder` DSL (`insert_before`, `insert_after`, `use`, `replace`, `delete`).

For example, if you need to trigger your own business logic immediately after a tool finishes executing:

```ruby
# app/agents/benchmark_agent.rb
class BenchmarkAgent
  def self.configure_tool_middlewares(builder)
    builder.insert_after(SolidLoop::ToolMiddlewares::ToolExecution, BenchmarkEvaluatorMiddleware)
  end
end

# app/services/benchmark_evaluator_middleware.rb
class BenchmarkEvaluatorMiddleware
  def initialize(app)
    @app = app
  end

  def call(env)
    @app.call(env) # Pass control downstream (the tool is logged and actually executed)

    # RESPONSE PHASE: After the tool acts, we run our custom evaluation:
    BenchmarkToolEvaluator.call(env.tool_call)
  end
end
```

---

## 2. Default Tool Middlewares Stack

During a `ToolExecutionJob` (which is typically enqueued by `LlmCompletionJob` when `tool_calls` are present), the layers execute in the following order:

### 1. `ErrorHandling`
* **What it does:** A global catch-all error handler for exceptional situations. Wraps all nested layers.
* **Request Phase:** Passes control down the pipeline.
* **Response Phase:** If an unhandled exception (`StandardError`) propagates up from inner layers, it is logged to the Rails console with a backtrace. The `SolidLoop::ToolCall` record is updated with `is_success: false` and the `error_message`. The parent `SolidLoop::Loop` gracefully assumes a `failed` status. Exception: `CancellationError`, which safely aborts execution.

### 2. `AgentInitialization`
* **What it does:** Instantiates the AI agent class.
* **Request Phase:**
  1. Relies on the pre-fetched ActiveRecord context (`env.loop`) populated by the worker.
  2. Initializes an instance of the required AI Agent class (e.g., `BenchmarkAgent` or whatever is defined in `loop.agent_class_name`).
  3. Stores the agent back into the state object (`env.agent`).

### 3. `EventLogging`
* **What it does:** Responsible for logging telemetry (requests and responses to external tools) into the `SolidLoop::Event` table.
* **Request Phase:** Passes control down the chain.
* **Response Phase:** On the way back up, the layer inspects `Context.metadata`. If lower layers (like `ToolExecution`) executed an MCP server call and populated network parameters (TCP/IP logs, `mcp_request_data`, `mcp_response_data`), `EventLogging` will save or update a record of this interaction in the database for the debug event log.

### 4. `ToolExecution`
* **What it does:** The primary worker layer. It transforms a `tool_call_id` into a Ruby code invocation or an MCP server call, measures execution time, and persists the result.
* **Request Phase:**
  1. Searches for `function_name` among the `allowed_tools` Ruby classes.
     * **Ruby Role:** If found — it executes the `call` method, measures the duration, increments `duration_tools` on the `Loop`, and successfully completes the run.
  2. If a matching Ruby class is not found, it searches among active **MCP servers**.
     * **MCP Role:** If found — it triggers the MCP session and saves `mcp_log`, `mcp_request_data`, and `mcp_response_data` into `Context.metadata` for the `EventLogging` layer.
  3. On failure — records the error string directly into `ToolCall.result`.
* This layer returns control to the `Pipeline` immediately after execution (it does not invoke `@app.call(env)` if it successfully executed the tool, halting the downstream dive).

### 5. `ResponseCreation`
* **What it does:** The layer responsible for advancing the LLM dialogue. It converts the tool's output into a format suitable for the neural network.
* **Response Phase:**
  1. Creates a new `SolidLoop::Message` with the role `"tool"`, linking it via `tool_call_id` to the tool we just executed, and assigns the final result (output payload) to the message's content.
  2. Analyzes the parent `assistant` message: **"Are there any pending, unexecuted tools left for this LLM step?"** (For example, the model issued 3 parallel `tool_calls`).
  3. If we have just finished the *last* pending parallel `tool_call`, the layer enqueues `SolidLoop::LlmCompletionJob.perform_later`, returning control to the LLM so it can read the tool responses and continue generating text.
