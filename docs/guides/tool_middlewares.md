# Tools Middlewares Architecture in SolidLoop

## 1. Middleware Principles

The execution of agent-side tools (`ToolExecutionJob`) in `SolidLoop` also utilizes the **Chain of Responsibility (Middleware)** pattern to encapsulate functionality and provide extensibility.

**Why is this needed?**
Monolithic background jobs are notoriously difficult to maintain:
1. Every tool uses the MCP interface, either through an in-process `Toolset` or another MCP transport. Middlewares separate policy, telemetry, execution and response creation.
2. The logic for saving telemetry Events, calculating elapsed duration, and creating the new `tool` message in the loop must be reusable and isolated.

**How it works:**
- Execution begins by initializing a shared `SolidLoop::Pipeline::ToolContext` containing the `tool_call_id`.
- Middlewares are executed sequentially through an array (`Pipeline.new(middlewares).call(context)`).
- The stack guarantees that even if a tool throws an error within Ruby code or an MCP server is unreachable (Connection Timeout), the system gracefully logs the error, updates `is_success: false`, and transitions the conversational loop to the `failed` state without crashing the ActiveJob thread.

**Extensibility (Custom Middlewares):**
Unlike the global LLM initializer, tool execution configuration is delegated to the **specific agent instance** handling the loop.
An agent can implement `configure_tool_middlewares(builder)` and explicitly insert custom layers into the framework's baseline stack using the `Pipeline::Builder` DSL (`insert_before`, `insert_after`, `use`, `replace`, `delete`).

For example, if you need to trigger your own business logic immediately after a tool finishes executing:

```ruby
# app/agents/benchmark_agent.rb
class BenchmarkAgent < SolidLoop::Base
  def configure_tool_middlewares(builder)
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
* **What it does:** Resolves the persisted call against the loop's MCP tools,
  invokes it and commits a terminal `executed_at` checkpoint with the result.
* Duplicate jobs serialize on the `ToolCall` row. Once `executed_at` is set,
  later jobs reuse the persisted result and do not invoke the tool again.
* MCP `isError` results are persisted with `is_success: false`; they remain
  normal tool responses so the model can self-correct.
* A policy middleware can call
  `env.skip_execution!(result:, success: false)` and continue downstream. The
  supplied result is checkpointed and emitted without invoking MCP. Returning
  without calling downstream still holds the step for approval.
* The layer always invokes `@app.call(env)`, allowing `ResponseCreation` to use
  the same path for executed, rejected and replayed results.

### 5. `ResponseCreation`
* **What it does:** The layer responsible for advancing the LLM dialogue. It converts the tool's output into a format suitable for the neural network.
* **Response Phase:**
  1. Creates a new `SolidLoop::Message` with the role `"tool"`, linking it via `tool_call_id` to the tool we just executed, and assigns the final result (output payload) to the message's content.
  2. Creates the response idempotently; replaying the same job cannot create a
     duplicate `tool` message.
  3. Advances the turn according to the agent's execution mode (see below). Only
     after *all* results exist does it conditionally queue the next LLM turn, and
     that completion gate is fenced by the execution token so exactly one job
     queues the next turn.

## 2b. Parallel vs. sequential tool execution

An assistant turn can return several tool calls. `SolidLoop::Base#sequential_tool_calls?`
selects how they run; the single flag gates both emission and ordering:

| | `sequential_tool_calls? == false` (default) | `sequential_tool_calls? == true` |
|---|---|---|
| **Emission** (`ResponseParsing`) | enqueues **every** call at once → they run in parallel across workers | enqueues **only the first** call |
| **Ordering guard** (`ToolExecutionJob`) | not applied; any call may run first | rejects any job that is not the first unresolved call |
| **Continuation** (`ResponseCreation`) | does not chain; each job only fires the completion gate once every result exists | chains the next unresolved call in model order after each result |
| **Completion gate** | identical in both modes — the job that commits the *last* result queues the next LLM turn |

Safety is orthogonal to ordering and holds in both modes: execution-token
fencing rejects stale-turn jobs, and the `executed_at` checkpoint makes a
re-delivered job replay its persisted result instead of re-invoking the tool. In
parallel mode the N jobs serialize their response creation on the assistant
message row, so exactly one of them observes "all resolved" and queues the next
turn.

`resume!` mirrors emission: it re-enters every unresolved call for a parallel
agent (so a half-finished multi-call turn cannot stall) and only the first for a
sequential agent.

## 3. Pause, resume and HITL

`Base#resume!` inspects the latest assistant tool turn. If a tool result is
missing, it re-enqueues that exact step; it starts a new LLM turn only when no
tool step is unresolved. This is the same re-entry primitive an approval action
uses after changing its host-owned decision to approved.

Loop transitions are conditional and fenced by an execution token. A worker
from before a pause/resume cycle cannot complete or fail the new generation.
Pausing between tool execution and response creation is safe: resume replays the
persisted checkpoint without repeating the tool.

`executed_at` prevents duplicates after a result is committed. It cannot provide
exactly-once semantics if a process dies after an external side effect but before
the database checkpoint commits. For that window SolidLoop supplies a stable
per-`ToolCall` idempotency key with every invocation — `ctx.idempotency_key` for
in-process handlers, `_meta["solidloop/idempotencyKey"]` on the wire (see
`docs/guides/mcp_transports.md`). Irreversible remote tools should dedupe on it.

Approval records, approvers, reasons and deadlines remain host concerns. A
generic pause TTL is intentionally not provided because `paused` also represents
manual pauses and safety limits. Hosts should put `expires_at` on the approval,
resolve approval/timeout races under a lock and use `skip_execution!` to emit an
expired or rejected result.

**HITL is cleanest under `sequential_tool_calls? == true`.** With sequential
execution there is a single in-flight tool at a time, so an approval gate has one
unambiguous step to hold, approve or reject before the next call is dispatched.
`skip_execution!` still works in either mode, but the parallel default puts every
call from the turn in flight simultaneously, so per-tool approval must gate each
of the concurrent jobs independently. Agents that gate tools on human approval
should opt into sequential execution.
