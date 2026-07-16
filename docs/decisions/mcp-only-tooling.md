# Decision: MCP-Only Tooling (removal of native Ruby tools)

> **Status: implemented in 0.0.3.**

**Date:** 2026-07-08
**Companion:** [mcp_transports.md](../guides/mcp_transports.md) — reference documentation for the new entities.

## Decision

SolidLoop drops the native Ruby tool path entirely. **Every tool is an MCP tool.**
MCP becomes the single tool *interface*; transports are pluggable *implementations*
behind a small port (`SolidLoop::Mcp::Transport`):

| Transport | What it is | Ships with the gem |
|---|---|---|
| `Mcp::HttpTransport` | Streamable-HTTP MCP (today's `McpClient` Faraday path) | yes (reference adapter) |
| `Mcp::Toolset` | In-process MCP server over the host app's service layer — the new home for what used to be native Ruby tools | yes (base class + DSL) |
| `Mcp::StdioTransport` | Ephemeral child-process MCP server, spawn-per-call | yes, with a restricted contract |
| custom | Anything implementing the port | user-provided |

Users group their tools into domain toolsets ("search", "weather", "files" …) —
each toolset is a logical MCP server. Transports can be mixed per agent: one domain
external over HTTP, another in-process, another stdio.

## Why

1. **One execution path.** Today `ToolExecution` middleware has two resolution
   branches (Ruby class match by `FUNCTION_NAME`/class name, then `mcp_tools`
   lookup), `MessageBuilding` merges two schema sources, and the unknown-tool
   message unions both lists. All of that collapses to one path: `loop.mcp_tools`.
2. **Uniform observability.** Every tool call becomes a JSON-RPC envelope with a
   wire log and an admin event — native calls today bypass the MCP logging.
3. **Uniform discovery.** Schemas always come from `tools/list`; no more
   hand-written `to_tool_spec` on ad-hoc classes.
4. **Ports & adapters.** The transport port makes "local MCP" a first-class
   concept instead of a special case, and lets users bring their own transport.
5. **Timing.** At decision time, 0.0.1 and 0.0.2 were internal milestones;
   0.0.3 became the first public release. The native-tool API could therefore
   be removed cleanly, with no deprecation cycle and no external users to
   migrate.

## What is removed / changed (blast radius)

Removed:
- `SolidLoop::Base#tools` (`attr_accessor :tools`, `app/models/solid_loop/base.rb`).
- The "Try Ruby Tool" branch in `ToolMiddlewares::ToolExecution#call`
  (constantize + `FUNCTION_NAME`/class-name matching) and the native half of
  `build_unknown_tool_message`.
- The native merge in `Middlewares::MessageBuilding`
  (`env.agent.tools.map { .to_tool_spec }`); payload tools become
  `env.loop.mcp_tools.ordered.map(&:to_tool_spec)` only.
- The `to_tool_spec` / `FUNCTION_NAME` conventions for user tool classes
  (dummy app `CheckTaskTool`, `RaisingTool` are rewritten as a test toolset).

Changed:
- `McpClient` delegates all I/O to a `Transport` (see companion doc); the current
  Faraday code moves verbatim into `Mcp::HttpTransport`.
- `McpSessionInitializer` / `McpToolExecutionService` stop reading Faraday
  internals (`resp&.env&.method`, response objects) and consume the
  transport-agnostic `Mcp::Result` instead. Wire logs keep working for every
  transport — this preserves the observability requirement from
  `docs/decisions/ruby_llm_rejected.md`.
- `Base#mcps` config accepts new entry forms (`toolset:`, `transport:`, `prefix:`)
  alongside today's `url:` form. See companion doc.
- `McpSession` gains `transport_kind` (`http` / `local` / `stdio` / `custom`).
  Nothing is published yet, so the column goes directly into the init
  migration (`20260408000100_solid_loop_init.rb`).
- Unknown-tool feedback message lists `loop.mcp_tools.pluck(:name)` only.

Unchanged:
- `McpSession` / `McpTool` persistence, per-loop session rows, the admin UI,
  the MCP Inspector, `tools:` whitelists and `required_tools` validation,
  the `mcp://<server>/<tool>` metadata URL — all apply uniformly to every
  transport.

## Migration guide (native tool → toolset)

Before (0.0.2):

```ruby
class CheckTaskTool
  FUNCTION_NAME = "check_task"
  def self.to_tool_spec = { type: "function", function: { name: "check_task", ... } }
  def call(tool_call) = "Task verified: #{tool_call.arguments["path"]}"
end

class MyAgent < SolidLoop::Base
  def tools = [CheckTaskTool]
end
```

After:

```ruby
class TaskTools < SolidLoop::Mcp::Toolset
  server_name "tasks"

  tool "check_task",
       description: "Verifies the task completed successfully",
       input_schema: { type: "object",
                       properties: { path: { type: "string" } } } do |args, ctx|
    "Task verified: #{args["path"]}"
  end
end

class MyAgent < SolidLoop::Base
  def mcps = [ { name: :tasks, toolset: TaskTools } ]
end
```

## Known trade-offs

- **Ergonomics tax.** The 80% case "expose one Ruby method as a tool" gets a
  toolset + explicit JSON schema instead of a bare class. The toolset DSL is the
  make-or-break piece; it must stay one-screen simple. Mitigation: schema
  helpers and a generator are on the table if the raw DSL feels heavy.
- **stdio does not fit the durable-async core cleanly.** A stdio server's
  session state lives in a child process owned by whichever worker spawned it;
  the next tool call runs in a different job, possibly on a different machine.
  `StdioTransport` therefore has a restricted contract: spawn-per-call,
  stateless servers only, no cross-round server memory. Stateful stdio servers
  (running shells, browser sessions, REPLs) are explicitly unsupported.
- **Tool-name collisions** become likely with several servers per agent; solved
  with per-entry `prefix:` + hard validation at session init (companion doc).

## Out of scope (future work, deliberately not designed here)

- Per-tool execution policy (`auto` / `requires_approval`) for HITL gating —
  orthogonal layer on top of `ToolExecution`; the toolset/port design leaves
  room for it but does not define it.
- Server-initiated MCP notifications / streaming `tools/call` over local and
  stdio transports; first iteration is synchronous request/response only.

Serving toolsets over HTTP and consuming MCP resources/prompts were subsequently
implemented in 0.0.4; see [mcp-server.md](mcp-server.md) for the settled design.
