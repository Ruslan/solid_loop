# Decision: MCP Server (serving toolsets over Streamable HTTP)

> **Status: implemented in 0.0.4.**

**Date:** 2026-07-09
**Builds on:** [mcp-only-tooling.md](mcp-only-tooling.md) — toolsets as logical MCP
servers; this doc settles the open questions listed in its out-of-scope section.

## Decision

`SolidLoop::Mcp.server(toolset, auth:)` builds a mountable Rack endpoint that
serves **one toolset** to external MCP clients over Streamable HTTP. Exposure
is the mount itself — no registry, no global config:

```ruby
# config/routes.rb (host app)
mount SolidLoop::Mcp.server(RpcTools,    auth: McpAuth.new)      => "/rpc"
mount SolidLoop::Mcp.server(ReportTools, auth: ReportAuth.new)   => "/tools"
# AdminTools is simply not mounted — it stays in-process only.
```

Each endpoint is the mirror image of `Mcp::HttpTransport` over the same port:
the POST body is parsed and handed to `Toolset#deliver` — the exact method the
in-process agent path calls. There is no second dispatch implementation, so
local and remote behavior cannot drift. Define a toolset once; the durable
agent loop consumes it in-process, external agents (Claude Code, other apps)
consume the same tools remotely, with shared schemas, wire logs and admin.

## Why mount-per-toolset (not one engine with a registry)

An earlier sketch had a single `ServerEngine` mount plus a
`config.mcp_server = { toolsets: [...] }` registry with path-per-`server_name`
routing. Rejected in favor of one mount per toolset:

- **Exposure is explicit and local.** What is served is exactly what is
  mounted, readable in `routes.rb`; keeping a toolset internal means *not
  writing a line*, instead of remembering to exclude it from a registry.
- **The host owns the paths.** `/rpc`, `/tools`, `/api/mcp/search` — any
  path, independent of `server_name`; no coupling between a class-level name
  and public URL layout.
- **Auth is per-server by construction.** Different toolsets can carry
  different authorizers (or the same instance) without inventing per-entry
  config syntax.
- **Less machinery.** No registry, no boot-time duplicate-`server_name`
  validation, no `<mount>/<server_name>` routing layer — route uniqueness is
  the router's job.

The endpoint is a plain Rack app (not a `Rails::Engine`): it serves a single
path with POST/GET/DELETE semantics and needs no routes, views or isolation.
It also keeps the auth posture structurally separate from the admin engine,
which is intentionally unauthenticated inside the gem (host-protected, like
Sidekiq Web) — the opposite of this endpoint (see Auth).

## Auth: fail-closed, authorizer object, principal

- Transport: `Authorization: Bearer <token>` — symmetric with what
  `HttpTransport` sends as a client.
- `auth:` is a **required argument** — `Mcp.server(toolset)` without it raises
  at boot. Fail-closed is structural: an endpoint without an authorizer cannot
  exist, in any environment. There is no anonymous mode and no development
  bypass; serving without real auth must be written explicitly
  (`auth: ->(_token, _request) { :anonymous }`).
- The authorizer is any object responding to
  `call(token, request) -> principal | nil` — a lambda for trivial cases, a
  host class when the logic deserves a home:

  ```ruby
  class McpAuth
    def call(token, request)
      client = ApiClient.active.find_by(token: token)
      return nil unless client
      return nil unless client.ip_allowed?(request.remote_ip)

      client
    end
  end
  ```

  It receives the raw bearer token (`nil` if the header is absent or
  malformed) and the `ActionDispatch::Request`. Returning `nil` → `401`,
  empty body; the wire log records the rejection. Any other value becomes the
  **principal** for the call.
- No token model / storage in the gem. Host apps already own API-token
  persistence and rotation; an authorizer object subsumes bearer lists, DB
  lookups and per-token IP allowlists without the gem designing any of them.

## CallContext gains `principal`

```ruby
CallContext = Struct.new(:agent, :loop, :principal, keyword_init: true)
```

The principal is the answer to "*who is calling*". In-process, that answer is
already structural — the agent and its loop. An external caller has neither;
the principal (whatever the authorizer returned: an `ApiClient` record, a
user, a symbol) is the caller's identity for authorization decisions inside
handlers (tenant scoping, per-client capability checks), for the audit trail
(events/admin show who did what), and for the future HITL policy layer.

| Caller | `agent` / `loop` | `principal` |
|---|---|---|
| In-process agent (`toolset:` entry) | set | `Base#mcp_principal` (subject by default) |
| External client via `Mcp.server` | `nil` | authorizer's return value |

This is a **contract change for every toolset handler**: `ctx.agent` and
`ctx.loop` are no longer guaranteed. A toolset that reads loop state must
either guard (`ctx.loop or raise`) or simply never be mounted — serving is
opt-in per mount, so agent-only toolsets are unaffected by default. The
dummy-app toolsets are the canary; the guide documents the pattern.

`keyword_init` construction keeps every existing
`CallContext.new(agent:, loop:)` call site source-compatible.

## Inbound sessions: dedicated model

A new table (new migration — the init migration is frozen since 0.0.3
published), not a reuse of `McpSession`:

```ruby
create_table :solid_loop_mcp_inbound_sessions do |t|
  t.string :server_name, null: false
  t.string :session_id,  null: false, index: { unique: true }
  t.string :principal    # human-readable label for admin (principal.to_s)
  t.datetime :last_used_at
  t.datetime :terminated_at
  t.timestamps
end
```

`McpSession` is shaped around the loop (`belongs_to :loop`, uniqueness scoped
to `loop_id`, `transport_kind`, tool sync) — none of which applies inbound.
Overloading it with a nullable loop and a `direction` flag would poison every
existing per-loop invariant for a model that shares only a name.

**Why persist inbound sessions at all** (toolsets are stateless by default,
and Streamable HTTP even allows running session-less):

1. **Observability anchor.** `events.eventable` is `NOT NULL` polymorphic;
   inbound wire logs need a record to hang off, and "this client's
   connection" is the natural one — all calls of one client session group
   under one row.
2. **Admin visibility.** Who is connected to which server, as which
   principal, since when, last activity — the shared-admin story is the
   product's differentiator versus commodity MCP-server gems.
3. **Session-id honoring.** Toolsets minting real ids via `on_initialize`
   (same hook the in-process path honors) need the server side to recognize
   them on subsequent requests and `404` unknown/expired ids
   (spec-compliant re-initialize signal).

The session-less alternative (never emit `Mcp-Session-Id`, relax
`events.eventable`) was considered and rejected: it saves one small table but
loses all three points above.

Lifecycle:

- `initialize` → endpoint calls the toolset's `on_initialize`; `nil` → a UUID
  is minted. Row created, id returned in the `Mcp-Session-Id` header.
- Subsequent requests carry `Mcp-Session-Id`; missing header → `400`,
  unknown or terminated id → `404`; `last_used_at` touched on use.
- `DELETE` with a session header → session **terminated, row kept**
  (`terminated_at`), `204`. Destroying the row would cascade into its events —
  a client must not be able to erase its own audit trail with one request.
- No TTL/eviction in 0.0.4; rows are cheap and admin-visible. 0.0.5 adds
  age-based retention: with `config.mcp_inbound_session_retention` set,
  `SolidLoop::Janitor` deletes sessions older than that by `created_at`, and
  their events with them. It stays `nil` (keep everything) by default.

## Observability

Every inbound request writes a `SolidLoop::Event`, same envelope shape as
outbound MCP events: `eventable` = the inbound session, `loop_id` = `nil`
(column is already nullable), `request_data`/`response_data` = the JSON-RPC
envelopes, plus a wire log. Admin: inbound sessions get index/show pages next
to outbound `McpSessions`; events appear in the existing Events UI.

## Protocol scope (deliberately narrow)

| Feature | 0.0.4 answer |
|---|---|
| `POST` single JSON-RPC request | ✅ single `application/json` response |
| JSON-RPC notification (no `id`) | ✅ `202 Accepted`, empty body |
| `initialize` / `tools/list` / `tools/call` | ✅ via `Toolset#deliver` (unchanged) |
| `prompts/list` / `prompts/get` | ✅ new `prompt` DSL on `Toolset` (benefits the in-process path too); `prompts` capability advertised only when defined |
| `DELETE` (session termination) | ✅ `204` |
| **`GET` (SSE stream)** | ❌ **`405 Method Not Allowed`** — the spec's no-stream option; no half-working stream, revisit only if a real client cannot connect without it |
| JSON-RPC batch (array body) | ❌ `-32600` (removed from the MCP spec anyway) |
| `resources/*` (server side) | ❌ not in 0.0.4 (client-side *consumption* is a separate 0.0.4 workstream) |
| Server-initiated notifications / streamed `tools/call` | ❌ out of scope (unchanged from 0.0.3 decision) |
| Malformed JSON | `-32700` envelope |

Protocol errors ride HTTP 200 with a JSON-RPC `error` object (matching
`Toolset#deliver` today); HTTP status codes are reserved for transport-level
outcomes (401/404/405/202/204).

## Positioning guardrail

`fast-mcp` and `action_mcp` already serve MCP from Rails — the endpoint is a
commodity. The differentiator is one toolset consumed by the durable agent
loop in-process *and* served externally, with shared schemas, wire logs, admin
and (future) HITL policy. Every feature request that exists to match dedicated
server gems is a scope trap; the table above is the tie-breaker.

## Known trade-offs

- **`405` on GET locks out SSE-requiring clients.** Accepted: Streamable HTTP
  explicitly permits servers that never open a stream, and the clients we
  target (Claude Code, `McpClient` itself) operate request/response.
- **Object-based auth means no out-of-the-box token admin.** Accepted: the gem
  avoids owning credential storage; hosts wire their existing API-auth into a
  small authorizer class.
- **N toolsets → N mount lines.** Accepted: that verbosity *is* the exposure
  audit trail.
- **Stateless bias.** Sessions minted by `on_initialize` are persisted, but
  the endpoint offers no affinity or server-side state storage beyond the
  row; a toolset holding real per-session state in memory will break under
  multiple app processes — same restriction the in-process path already has,
  now documented for the mount.

## Out of scope (future work)

- Per-tool execution policy (`auto` / `requires_approval`) — the principal is
  deliberately available to a future HITL layer, but 0.0.4 does not define it.
- Server-side `resources/*` DSL, SSE, rate limiting, inbound-session TTL.
- OAuth flows — bearer-token authorizer only; hosts needing OAuth terminate it
  in front of the mount.
