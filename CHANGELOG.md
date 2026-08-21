# SolidLoop Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.0.5] - 2026-08-20

#### Fixed
- **A rejected tool call put `"name": null` on the wire and killed the loop
  permanently on strict servers.** When a model sends tool-call arguments that
  are not valid JSON, SolidLoop answers with a "Tool call rejected" tool message
  asking it to resend — correct, but that call never becomes a `ToolCall` row,
  so the `tool_call_id -> function_name` lookup for the next request resolved to
  `nil` and the tool message went out with a null `name`. vLLM ignored it;
  llama.cpp rejects the whole request with `Failed to parse messages: type must
  be string, but is null`, and because the offending message stays in history
  the loop then fails on **every** retry rather than recovering. The lookup is
  now seeded from the assistant message's `tool_calls_raw` (where the name is
  still present) before the persisted rows override it, and `name` is omitted
  rather than sent as null when it cannot be resolved at all.
- **The `gemini` dialect read thought parts wrong, so on a thinking model the
  reasoning and the answer swapped places.** `thought` on a Gemini part is a
  *boolean flag* — the summary text sits in `text`, the same key an ordinary
  answer uses. The dialect read `part["thought"]` as the reasoning (yielding
  `true`) and then took the first part carrying a `text` as the answer, which on
  a thinking response is the thought part. It also looked for `thoughtSignature`
  on the candidate, where it never appears: signatures ride on a part — the
  thought part, or the `functionCall` part on a tool-calling turn — so no
  signature was ever captured and `:gemini_signed` could not work. Outbound
  parts were built in the same wrong shape (`{ thought: "<text>" }`). The test
  emulator encoded the same misreading, which is why the suite stayed green.
  Verified against `ruby_llm`'s Gemini protocol, which handles all four cases.

#### Changed
- **Reasoning from earlier turns now goes back in each provider's own field
  instead of being welded into `content`.** `reasoning_strategies` defaulted to
  `[:xml]` for every dialect, which prepends `<think>…</think>` to the assistant
  message body — the shape no provider can strip, and the shape every provider
  bills. Because it lives in the body it is re-sent and re-charged on every
  subsequent turn and compounds over a run; a long agent loop can end up
  spending a large fraction of its context window on repacked reasoning, and
  hit the window ceiling because of it.

  Measured with vLLM's `/tokenize` on the Qwen3 chat template, one six-message
  conversation cost **1438** prompt tokens welded, **108** in
  `reasoning_content`, and **108** with the reasoning omitted entirely — the
  template drops the field from history, as Qwen3's own guidance asks. The
  equality is the point: welding is not a different encoding of the same
  request, it re-shows the model its own past thoughts as ordinary text, and on
  this template it costs ~13x the tokens to do something the model's authors
  advise against.

  `SolidLoop::Base#reasoning_strategies` now defaults to `nil`, meaning "ask the
  dialect", and each dialect answers with the shape its provider actually has a
  slot for:

  | Dialect | Default | Wire shape |
  | --- | --- | --- |
  | `open_ai` | `["reasoning_content"]` | `reasoning_content` on the assistant message |
  | `anthropic` | `[:anthropic_signed]` | `{ type: "thinking", thinking:, signature: }` block, first in `content` |
  | `gemini` | `[:gemini_signed]` | `{ thought: true, text:, thoughtSignature: }` part |

  The two signed shapes carry a provider-issued signature, which the dialects
  now capture into `message.metadata["thought_signature"]` (`anthropic` did not
  read it at all before). Both providers reject an unsigned block, so the signed
  strategies are all-or-nothing: **messages written before this release have no
  signature**, and a resumed older loop sends no reasoning for those turns
  rather than a payload that would 400. Write `[:anthropic_signed, :xml]` to
  keep the old welding as a fallback — `:xml` now fires exactly when a signed
  strategy could not, instead of being suppressed by its mere presence.

  **This changes the wire payload for hosts that never set
  `reasoning_strategies` explicitly.** Restore the old behaviour with
  `def reasoning_strategies = [:xml]`. A subclass that called `super` and
  appended to the result must now handle `nil`. The token saving is specific to
  templates that drop the field; re-run the comparison against a new model
  before assuming it carries over.

#### Added
- **"Tools as typed output" is documented, with a supported way to end a loop
  from the host.** Where tools are a typed output format rather than a
  conversation — a batch turn of twenty atomic writes, one call per labelled
  item, one per file in a codemod — the loop still schedules a further turn once
  every call succeeds, and that turn is a paid request whose content is the word
  "done". The README now shows a middleware that ends such a loop itself,
  reaching a terminal state indistinguishable from a model-driven completion one
  request sooner, and spells out the three details that are load-bearing:
  placement before `NetworkCalling`, returning without calling downstream, and
  keeping `expected_execution_token:`. No new API — it uses
  `configure_llm_middlewares` and `Loop#transition_status`, both already public —
  but the behaviour is now pinned by
  `spec/integration/host_driven_completion_spec.rb` so it cannot break silently.
  The section also says why raising `LimitExceededError` instead is a trap: it
  ends in `paused`, which `resume!(from: %i[paused failed])` is documented to
  pick back up.
- **`docs/validation.md` — what SolidLoop has been run against, and what it has
  not.** 0.0.5 was exercised under sustained agentic load on local inference
  (llama.cpp with `--jinja` / `--kv-unified` and vLLM, Qwen3 27B, two consumer
  GPUs) through the `open_ai` dialect; that surface is stricter than the hosted
  API and is where the `"name": null` defect above was found. The page is equally
  explicit about the gaps: the native `anthropic` and `gemini` dialects have
  never made a live call, hosted providers were last exercised in 0.0.4 through
  the `open_ai` dialect, and the durability design has not had a long production
  soak. Reports from other providers and scales are welcome.
- **The cost of carried reasoning is now a number on the message.** Each
  assistant message's `metadata["reasoning_carried"]` records what that
  request's prompt spent on earlier turns' reasoning — `messages`, `chars`,
  `inline_chars` (the part welded into `content`, which every provider bills)
  and `tokens_est`. Previously the only way to see it was to reconstruct it from
  message lengths after the fact, which is why the 40% above went unnoticed.
- **`Base#resume!` takes `from:` to narrow which statuses it will re-enter.**
  It has always resumed `completed` loops as well as `init`/`paused`/`failed`,
  which is right for continuing a finished conversation and wrong wherever a
  loop has already reported a final result: the resumed turn appends to a run
  that was over. Hosts had no way to say "restart what stalled, leave finished
  runs alone" short of checking the status themselves before calling. The
  default is unchanged (`SolidLoop::Loop::RESUMABLE_STATUSES`), and passing a
  status resume can never reach (`running`, `queued`) raises `ArgumentError`
  instead of no-opping forever.
- **Automatic retry of transient LLM failures.** A 429 or 5xx from a hosted
  provider killed the whole loop on first occurrence — including a shared-model
  429 that carried `Retry-After: 30`, i.e. the provider's own instruction to
  wait was discarded and the run failed instead. `Adapters::Native` now re-sends
  such a response up to `SolidLoop.config.llm_retries` times (default 2) with
  exponential backoff, honouring `Retry-After` (delta-seconds and HTTP-date)
  over its own curve and capping any single wait at `llm_retry_max_delay`.
  Configurable via `llm_retries`, `llm_retry_base_delay`, `llm_retry_max_delay`
  and `llm_retry_statuses` (default `[408, 409, 429, 500, 502, 503, 504]`;
  400/401/403/404/422 are never retried). Two boundaries are deliberate: a read
  **timeout** is not retried (the full `read_timeout` already elapsed, the
  request may have been served, and repeating it multiplies the turn's wall
  clock), and a stream that has already handed a chunk to the caller is not
  retried (the assistant shell holds partial content, so a re-send would
  concatenate two generations — the latch is set where content is handed over,
  not when bytes arrive, so a streamed *error body* stays retryable). Backoff
  waits poll the cancellation check, so a pause/stop lands within a second
  instead of after the full delay. Retries appear in the wire log; `ttft` and
  `duration` describe the attempt that produced the answer.
- **Retention for events and inbound MCP sessions.** `solid_loop_events` (one
  row per LLM turn, tool call and inbound MCP request) and
  `solid_loop_mcp_inbound_sessions` grew without bound, with no way to trim
  them. `SolidLoop.prune!` (via the new `SolidLoop::JanitorJob`, on the existing
  `solid_loop_maintenance` queue) now applies `event_retention` and
  `mcp_inbound_session_retention`. **Off by default** — `nil` means keep
  forever, because silently deleting a host's audit trail on upgrade would be
  the wrong default. Deletes in batches of `janitor_batch_size` (default 1000)
  so a sweep never takes one long lock on a table being written to; idempotent
  and safe to run concurrently. Sessions are pruned by *creation* age rather
  than last use, so a client that never terminates and never returns cannot pin
  its row forever, and a doomed session's events go with it even when
  `event_retention` is unset. `SolidLoop.last_pruned_at` mirrors
  `last_reaped_at` as a liveness signal. Additive migration
  `SolidLoopAddRetentionIndexes` adds the `created_at` indexes the sweep needs,
  built `CONCURRENTLY` so it does not lock an append-only hot table.
- **`Mcp::Toolset` answers `ping`.** The base protocol requires a prompt reply
  with an empty result; the gem returned "method not found", which well-behaved
  clients read as a dead server.
- **`Mcp::Toolset.server_version`.** `initialize` reported
  `serverInfo.version = SolidLoop::VERSION`, so every mounted server announced
  the *gem's* version — semantically wrong (this is the version of the host's
  MCP server) and a needless disclosure of an internal detail. Declared next to
  `server_name`, inherited by subclasses, and still defaulting to
  `SolidLoop::VERSION`.
- **Dynamic tool and prompt catalogs.** The `tool` / `prompt` DSL registers at
  class-load time, which is wrong for a host whose catalog lives in the database
  and changes without a deploy — the only way out was to override `deliver` and
  intercept `prompts/list` / `prompts/get`. Four overridable instance methods —
  `available_tools`, `find_tool`, `available_prompts`, `find_prompt` — default
  to the DSL and are consulted on every request and by `capabilities`, so a row
  added a second ago is advertised on the next `prompts/list`.
- **`SolidLoop::FrozenLoopError`.** `Base#resume!` on an admin-frozen loop
  raised a bare `StandardError` carrying "Unfreeze in admin UI before resuming
  this loop", forcing hosts to match on the message text to tell an expected
  user-facing case (a 422) from a real fault — so rewording the message would
  silently turn their 422 into a 500. Now typed; still a `StandardError`, so
  existing rescues keep working.
- **`SolidLoop::Base#reasoning_effort` — a first-class hook, translated per
  dialect.** Passing effort through `llm_params` only ever worked on the OpenAI
  dialect, because the Anthropic and Gemini dialects rebuild the payload from
  scratch in `render_payload` and drop keys they do not know. The hook now sets a
  canonical `reasoning_effort` on the payload (mirroring how `max_tokens` works)
  and each dialect renders its own shape: OpenAI keeps the top-level
  `reasoning_effort`, Anthropic emits `output_config: { effort: ... }`, and
  Gemini emits `generationConfig.thinkingConfig.thinkingLevel` upper-cased.
  Defaults to `nil`, sending nothing. The level vocabulary differs by provider
  (OpenAI-compatible: minimal/low/medium/high; Anthropic adds xhigh and max;
  Gemini: LOW/MEDIUM/HIGH), so the value is passed through rather than validated
  — the provider is the authority on its own vocabulary. Note Gemini 2.5 takes a
  numeric `thinkingBudget` instead, which this hook does not emit.
- **`SolidLoop::Base#llm_params` — host-supplied LLM payload keys.** The built
  payload (`model`, `messages`, `stream`, `tools`) was closed, so a host could
  not send anything the gem does not model itself. An agent may now return a
  hash that `MessageBuilding#build_payload` deep-merges over the payload as its
  last step — `reasoning_effort`, `temperature`, `top_p`, `max_tokens`, or any
  provider extension. Merged last, so a host can also override a gem-set key
  (e.g. force `stream: false` for one agent). String keys are symbolized so they
  cannot produce a duplicate entry alongside a gem-set key. Defaults to `{}`,
  leaving the payload byte-identical for agents that do not override it. Keys
  reach the wire verbatim under the OpenAI dialect; the Anthropic and Gemini
  dialects re-render the payload, so only keys those dialects read survive.

#### Changed
- **The `Mcp::Toolset` envelope builders are public API.** Overriding `deliver`
  is the documented extension seam ("the toolset IS the transport"), yet the
  helpers an override needs to answer a request — `success_envelope`,
  `error_envelope`, `json_boundary`, `tool_result` — were private, so every
  override either reached through `send` or depended on private methods a patch
  release could rename. They are now public and covered by the compatibility
  promise.
- **Admin list pages show latency, liveness and wire outcome.** Every list page
  persisted the numbers that make a run diagnosable and then declined to display
  them, so the admin could say *that* something happened but never *how long it
  took* or *whether it worked* — a 608-second LLM read timeout had to be found by
  querying the database by hand. Concretely:
  - **Tool Calls** gains a DURATION column (`duration` was already persisted) and
    a LOOP column linked like the Events page, so a 0.24s `solve_task` and a 40s
    `fetch_url` are distinguishable and rows can be grouped by run without
    opening each one. Slow calls are colour-flagged rather than left as a number
    to be read. The FUNCTION filter was a free-text box the reader had to spell
    from memory; it is now a select built from the discovered MCP tools (which is
    the small, bounded side of that lookup — `DISTINCT function_name` over the
    ever-growing tool_calls table is not), and a filter naming a tool no longer
    advertised stays selectable instead of being silently reset to "All".
  - **Events** gains STATUS and DURATION. There is no status column in the
    schema — the outcome is buried in `response_data`, whose shape depends on
    which middleware wrote it — so it is now derived once: a persisted
    `http_status`, a transport/exception `error`, an MCP `isError` result (2xx
    but the tool failed, flagged amber rather than red), or an implied 200. An
    event with nothing recorded reads as "—", never as a success. Duration
    thresholds are per-family: a minute-long local LLM completion is normal, a
    minute-long MCP call is pathological, and one absolute threshold would have
    painted the page red and hidden the outliers again. Event badges were all
    the same blue; the LLM and MCP families now differ, and the MCP lifecycle
    chatter (`mcp_initialize` / `mcp_list_tools`) recedes into a quiet outline.
  - **Loops** gains WORK (`Loop#work_duration` — generation + tools, what
    `max_duration` budgets against), TOKENS (`tokens_total`) and LAST ACTIVITY.
    A loop that has worked 90 minutes used to look identical to one that was
    created 90 minutes ago and is hung. Last activity is derived from the loop's
    `updated_at`: the row is written at every turn commit AND by every lease
    renewal (`LeaseRenewer` sets `updated_at` explicitly), so it advances *during*
    a long generation, whereas messages are only written at turn boundaries and
    streaming appends use `update_columns`, which skips timestamps — and it needs
    no join. An active loop idle for minutes is flagged as likely stalled. COST
    lost its column: under local inference it read $0.00 on every row, so it now
    rides along under the token count and only when it is non-zero.
  - **MCP Sessions** no longer spends half the table on a 48-character session
    UUID: it is truncated head-and-tail with a copy-to-clipboard button carrying
    the full value. The reclaimed width shows the owning loop (with its status)
    and whether the session is still usable — a session is only ever reused while
    its loop can still run, so a completed/failed loop's session is history —
    plus how many tools discovery actually produced.
  - **Messages** shows `tokens_total` with the in/out split beneath it instead of
    the cryptic "P0+C0", falling back to the sum while a message is still
    streaming and its total has not been written yet.

  Associated data is fetched in bounded, narrow queries (one `pluck` per page for
  the tool-call → loop mapping and the session → loop/tool counts) rather than
  per row, and the Events and Messages lists now select only the columns they
  render: `log` and `request_data` alone were tens of KB per event, so a 50-row
  page was hauling megabytes of wire payload to draw a badge.
- **Admin message cards are compact and legibly bordered.** The card body was
  `white-space: pre-wrap`, so the ERB template's own indentation and blank lines
  rendered as content — the first line of every message came out indented and
  large gaps opened above the footer. Each block now owns its own `<pre>` and the
  container does not preserve whitespace. `--sl-border-color` was darker than the
  card it outlined and read as no edge at all; it is now lighter than the card
  surface. Padding and gaps are tightened throughout, and reasoning is collapsed
  behind a `<details>` toggle — it routinely runs to thousands of characters and
  used to push the per-turn metrics off-screen.
- **`max_duration` budgets accumulated WORK, not wall clock.** It was checked as
  `loop.created_at <= max_duration.ago`, so every minute a loop spent paused,
  failed, or waiting in a queue burned budget exactly like a minute of
  generation. A loop paused overnight was dead on arrival the moment it resumed,
  and one resumed after an outage could exhaust its budget having produced
  nothing. It now checks `Loop#work_duration` — `duration_generation +
  duration_tools`, both already accumulated on the success and failure paths —
  which is derived rather than stored, so it cannot drift from its inputs. Work
  lost to a hard kill is not counted, erring in the safe direction. Loops that
  previously died on wall clock now get the budget they were meant to have;
  hosts relying on `max_duration` as a hard wall-clock stop should add their own.
- **`Pipeline::Builder` positional edits raise instead of guessing.**
  `insert_before` silently inserted at the FRONT when the target was not found,
  `insert_after` silently APPENDED, and `replace` silently appended — so a typo,
  a renamed middleware, or a stale constant quietly rebuilt the pipeline instead
  of failing. The damage lands far from the cause: a middleware moved ahead of
  `AgentInitialization` sees an unpopulated context (`env.model_config` is nil),
  and one moved past the terminal link may never run. All three now raise
  `Pipeline::Builder::UnknownMiddleware`, whose message lists the stack in order
  and points at stale class objects as a likely cause. `delete` stays lenient:
  "this must not run" is unambiguous whether or not it is currently present.
- **Anthropic dialect default `max_tokens`: 8096 → 64000** (now the named
  `Dialects::Anthropic::DEFAULT_MAX_TOKENS`). Anthropic *requires* `max_tokens`
  on every request, so this dialect must supply one when the agent does not —
  unlike the OpenAI path, where an absent key lets the provider decide. The old
  value was an unexplained magic number (apparently a typo for 8192) an order of
  magnitude below the recommended default for streaming requests, which is what
  SolidLoop does by default; current Claude models accept up to 128k output
  tokens. A low cap truncates a turn mid-`tool_use`, costing a whole agent step
  rather than a sentence. Agents that set `Base#max_tokens` are unaffected;
  agents relying on the default will see longer completions and correspondingly
  larger bills — set `max_tokens` explicitly to keep a tighter ceiling.

#### Fixed
- **llama.cpp prompt tokens were undercounted by the entire cached prefix.**
  `LlmUsageParser::Llama` read `timings["prompt_n"]` as the prompt, but that
  field counts only the tokens the request had to PROCESS; the reused prefix is
  reported separately as `cache_n`. The prompt is their sum. The error compounds
  across an agent loop: in a 30-turn run the recorded prompt fell to ~500 tokens
  while the real context was ~37k, and 127 of 169 recorded turns stored
  `tokens_prompt_cached > tokens_prompt` — impossible if `prompt_n` were the
  whole prompt. Any capacity planning done from these figures (context per task,
  how many turns fit a KV budget) was off by roughly an order of magnitude.
- **`tokens_prompt_cached` is clamped to the prompt at the persistence
  boundary.** Cached tokens are a subset of the prompt; a provider reporting the
  two on different bases could previously persist a cache figure larger than the
  prompt it came from, so any derived hit rate exceeded 100%. Clamped in
  `ResponseParsing` rather than in one parser, because the invariant belongs to
  the row.
- **`Message#tps` is now persisted for every dialect, not just llama.cpp.** Only
  the llama parser reported a rate; the OpenAI, Anthropic and Gemini parsers
  hardcoded `0.0`, so the column stayed zero and every SQL aggregate over it read
  as "zero throughput" rather than "not measured" — silently, since 0.0 looks
  like a number. `ResponseParsing` now derives the rate from the decode window
  when the provider does not report one, and `Message#tps` prefers the persisted
  column so a Ruby read and a SQL aggregate cannot disagree (it still derives for
  rows written before this change). Derivation is guarded by
  `Message::MIN_DECODE_WINDOW`: when a whole response arrives in one chunk the
  decode window collapses toward zero and the naive quotient reached ~9200 tok/s
  on real traffic, so such turns store 0.0 and are excluded from averages.
- **`loop.error_message` is now redacted like the wire log.** `EventLogging`
  ran its payloads through `redact_credentials` while `ErrorHandling` wrote the
  raw exception message straight onto the loop. Harmless for header-auth
  dialects, but the Gemini dialect carries the API key in the URL query
  (`?key=…`) and a Faraday error message embeds the URL — so the key reached
  `error_message`, the admin UI, and any host API surfacing it. The rules moved
  to `SolidLoop::Redaction` and are now applied at every site that persists
  error text (`ErrorHandling`, `ResponseParsing`, `LlmCompletionJob`,
  `McpSessionInitializer`).
- **The gem's dev-only rake task no longer leaks into host applications.**
  `lib/tasks/coverage.rake` was auto-loaded into every host's Rake by
  `Rails::Engine`. A host with its own `coverage:report` got both bodies
  executed (Rake *merges* same-named tasks), and because a `namespace` block is
  not a Ruby module, `GROUPS` and `CoverageReporter` were defined on `Object` —
  colliding with the host's constants on every `rake`/`rails` invocation. Moved
  to `tasks/coverage.rake` (loaded explicitly by the gem's own Rakefile, and
  outside the packaged file list) with its constants under `SolidLoopDev`.
- **README's OpenAI `base_url` example was wrong.** It showed
  `https://api.openai.com/v1`, but `Dialects::OpenAi#completion_url` appends
  `/v1/chat/completions` itself — following the README produced
  `/v1/v1/chat/completions` and every request failed.
- **`subject_resolver`'s documented example could not work, and its links were
  unreadable.** The doc comment showed `main_app.user_path(...)`, but the
  resolver is invoked plainly as `resolver.call(loop)` and never `instance_exec`'d
  in a view, so `main_app` is not in its binding — the example is replaced with a
  runnable one using `Rails.application.routes.url_helpers`, plus the two
  properties a resolver must have: return nil for subjects it does not handle,
  and never raise. The rendered link also carried no class, so it fell back to
  the browser's default link blue, which is nearly unreadable on the dark admin
  background (the muted colour on the wrapping element does not cascade into an
  anchor).

- **Admin dashboard: charts that told the truth badly.** Six defects, all in the
  presentation layer, that together made the page harder to read than the raw
  JSON behind it.

  *Bar colour meant nothing.* `chartOptions.colors` carried three colours, and
  Chartkick spreads a colour array across the BARS of a single-series chart, not
  across series. So on LLM Calls 5 PM was blue, 6 PM green and 7 PM red — red,
  the colour every other surface in this admin uses for failure, applied to an
  hour purely because it was third in the list. Single-series charts now pin one
  colour to the whole dataset and red is reserved for failure data.

  *Time buckets were per-chart.* `date_trunc` only emits buckets that have rows,
  so a quiet hour vanished from one panel and not from its neighbour: Tokens
  showed 5/7/8 PM beside an LLM Calls showing 5–8 PM, and the two panels could
  not be compared by eye at all. Every series is now zero-filled onto one
  generated bucket list. That also surfaced a silent data bug: the window
  `24.hours.ago` needs 25 hourly buckets, two of which format to the same label
  ("9 PM"), and Chartkick keys a categorical series BY LABEL — the duplicate
  collapsed and the current hour's bar was drawn on top of yesterday's, 24
  columns from where it belonged. The window is now aligned down to a bucket
  boundary: exactly 24/30/12 whole buckets, unique labels, and KPI totals that
  equal the sum of the bars beneath them.

  *Tokens was drawn sideways.* It was a horizontal `BarChart` between two
  vertical `ColumnChart`s despite being the same value-per-time-bucket shape, it
  printed raw six-figure counts on its axis ("111401"), and it carried a legend
  for its one and only series. It is now a `ColumnChart` beside its siblings,
  with compact axis ticks ("111.4k") and a tooltip that also gives the exact
  count with thousands separators.

  *Three panels were permanently $0.00.* Hosts running local inference
  (llama.cpp) have no cost, so the Cost tile, the Cost line chart and Top Agents
  by Cost were dead weight — the last with its axis helpfully scaled to $1
  against three zero-length bars. When total cost for the window is zero those
  panels are replaced by two that were never surfaced anywhere in the admin
  despite the data being recorded all along: *Loops by status* (the first thing
  an operator wants to know) and *Throughput* — average TPS and TTFT from
  `solid_loop_messages.tps` / `.ttft`, the numbers that actually move when you
  change model or hardware. Only rows that measured something are averaged, and
  each metric reports its own sample count, because the two are not populated
  together: `tps` comes from providers that report their own timings, `ttft`
  only from the streaming path.

  *There was no loading or empty state.* Until the XHR resolved the tiles read
  "-" and four large boxes were blank — indistinguishable from a period with no
  activity, and from a request that had failed. Loading, empty and error are now
  three distinct, labelled states.

  *And the KPI tiles never said what they counted.* "LLM CALLS 75" over what
  window? The Hour/Day/Week toggle was invisible in the numbers it changed.
  Every tile and panel now names its window, and the stats endpoint returns it.
- **Middleware stacks are rebuilt on reload (`SolidLoop.reset_middlewares!`).**
  `llm_middlewares` / `tool_middlewares` are memoized on the `SolidLoop` module,
  which lives in `lib/` and is never reloaded, while the middleware classes live
  in the engine's `app/` and ARE reloaded in development. The memo therefore
  kept class objects from an earlier load, and since `Array#index` compares by
  `==`, every positional `Builder` call against a current constant missed its
  target. Combined with the silent fallback above this was invisible and
  destructive: host middleware landed at position 0 and crashed on a nil
  context, a host `to_prepare` that re-inserted on every reload accumulated
  duplicate copies, and a tool middleware could stop running entirely — silently
  dropping the data it was there to record. The Engine now resets the memo on
  `to_prepare`, before host initializers re-apply their own customization.
  Development-only in effect; production never reloads.
- **The admin loop page showed a permanently-zero "Total Duration".** It read
  `Loop#duration_total`, a column nothing has ever written (like `max_tokens`
  above, a declared field with no producer). It now shows `work_duration`. The
  vestigial column is left in place rather than dropped in a migration.
- **`resume!` sweeps orphaned `processing` assistant shells**, mirroring the
  cleanup `pause!` already did. A shell is born hidden + `processing` at the
  start of a streaming turn; the graceful-error path only finalizes the shell
  its own attempt created, and its token-fenced CAS no-ops once a resume has
  rotated the generation — so a turn that died while (or just before) the loop
  was resumed left its shell `processing` forever. Nothing else swept it: the
  reaper only sweeps shells off paused/terminal loops. The shell stays hidden,
  so this never affected the payload sent to the provider — it accumulated
  phantom "in flight" rows in the admin UI and made `processing` stop meaning
  "a turn is actually running".
- **`max_tokens` reaches the provider, and only when you ask for it.**
  `SolidLoop::Base#max_tokens` was a declared agent hook that nothing ever wrote
  into the payload, so overriding it did nothing: the Anthropic dialect always
  fell back to its own `8096` and the Gemini dialect dropped the key. It is now
  written into the payload by `MessageBuilding#build_payload` — but only when
  set. The default changed from `16 * 1024` to `nil`, meaning **no `max_tokens`
  key is sent at all** unless an agent opts in, letting the provider apply its
  own default rather than a silent gem-chosen cap. Agents that never overrode
  the hook see byte-identical requests; agents that did now get the value they
  asked for.

## [0.0.4] - 2026-07-16

#### Fixed
- Admin dashboard time-series charts no longer fail with "Error Loading Chart:
  This method is not implemented: Check that a complete date adapter is
  provided." Chart.js v4 requires a registered date adapter for the time scale;
  vendor `chartjs-adapter-date-fns` (bundled with date-fns) and load it after
  Chart.js and before Chartkick in the admin layout.
- Capture the failing LLM response in the wire-log `Event` on any non-2xx (e.g. OpenRouter `403`) — status, redacted response headers and a bounded (redacted) response body — and include that body in `loop.error_message` instead of the empty `"HTTP 403: "`; the streaming path now recovers the body the adapter drains via `on_data`, and connection/timeout failures are recorded too.
- Redact `Authorization`, `x-api-key`, `api-key`, and API-key query parameters from persisted LLM event URLs, wire logs, and exception messages.
- Treat MCP HTTP `404` responses as session loss so `session_recovery: :auto` can re-initialize mounted SolidLoop MCP sessions.
- Preserve Gemini signed reasoning through the complete reasoning-packer and request-rendering path.
- Resume unresolved tool steps before starting another LLM turn, with generation-token fencing so stale workers cannot overwrite pause/resume decisions.
- Checkpoint each completed tool invocation (`executed_at`) so a duplicate or retried job replays its stored result instead of repeating the tool — in both parallel and sequential execution modes.
- Preserve MCP `isError` as `ToolCall#is_success = false` while still returning the tool result to the model.
- **`ToolExecutionJob` now requires its generation token.** A job with no token, or one that does not match the loop's current `execution_token`, fails closed (no-op) instead of adopting the loop's token; the same applies to the mid-pipeline `loop_active?` checks. Legacy one-argument `ToolExecutionJob(tool_call_id)` jobs enqueued before this release will no-op — drain or `resume!` affected loops after deploying.
- **Sequential ordering is a checked invariant, not a convention.** Under `sequential_tool_calls?`, the first-unresolved guard runs under the parent assistant-message lock (the same lock results land under), and an out-of-order/stray/duplicate job no-ops **and re-dispatches the actual first unresolved call**, so a stray job self-heals the order instead of stalling the turn. Every "first/next tool call" selection goes through the explicit `ordered` scope.
- **All generation-owned writes are token-fenced.** Assistant/tool turn persistence, `triggering_message` state, loop counters and MCP session/tool sync now re-validate the execution token under the loop row lock (or a conditional re-check around network calls) before writing; a stale worker that lost a pause/resume race performs zero mutations instead of corrupting the current run.
- **Recovery only resumes the conversation tail.** `Loop#unresolved_tool_calls` starts from the newest visible user/assistant message and proceeds only when that tail is an assistant tool turn — an obsolete tool turn behind newer messages can no longer be resurrected.
- **State advancement and successor-job dispatch are atomic.** Every dispatch site (`ResponseParsing`, `ToolCallXmlParser`, `ResponseCreation`, `Base.start!`/`#resume!`) enqueues the next job *inside* the transaction that commits the state change; `SolidLoop::ApplicationJob` sets `enqueue_after_transaction_commit = false` so the enqueue participates in it. This requires a same-database transactional job backend (Solid Queue / GoodJob) — see the README's "Job backend requirement" section.

#### Added
- **Steering — enqueue a user message onto a live loop, delivered at the next
  turn boundary.** `Loop#enqueue_user_message(content)` stages a `role: user`
  message (`steering: true, is_hidden: true, status: pending`, new `steering`
  column + partial index) that is excluded from the in-flight turn and surfaced
  as still-pending; it is materialized (un-hidden, `status: success`) at the
  START of the next turn by `MessageBuilding#build_messages` via
  `Loop#drain_pending_steering!`. Because materialization runs at a resolved
  boundary and positions by `id`, the message always appends AFTER the last
  resolved exchange and never between an `assistant(tool_calls)` message and its
  tool results — the chat-format pairing invariant holds without special-casing.
  Enqueue is rejected on a terminal (`completed`/`failed`) loop; a `paused`
  (HITL) loop keeps the message pending until the next post-resume turn.
- **Steering messages are editable/cancellable while pending.**
  `Loop#edit_pending_message(id, content)` and `Loop#cancel_pending_message(id)`
  mutate/void a still-staged message; `Loop#pending_user_messages` lists them in
  enqueue order. Delivery is **exactly-once and crash-safe**: materialization
  flips `pending -> success` under the message row lock guarded by a `pending?`
  re-check, so a retried (or concurrent) turn build never re-delivers, and a
  concurrent edit/cancel either wins the lock (applies cleanly, delivered next
  turn) or loses it (sees the delivered status and is refused with
  `SolidLoop::SteeringError`) — never a half-applied state.
- **`SolidLoop::Mcp.server(toolset, auth:)` — serving toolsets over Streamable HTTP** (see `docs/decisions/mcp-server.md`): a mountable Rack endpoint per toolset (`mount SolidLoop::Mcp.server(SearchTools, auth: McpAuth.new) => "/mcp/search"`). The POST body dispatches straight into `Toolset#deliver` — the same method the in-process agent path calls — so one toolset is consumed locally and served externally with shared schemas, wire logs and admin. Exposure is the mount itself: an unmounted toolset is not exposed.
- **Fail-closed auth with a principal:** `auth:` is required at construction and is any object responding to `call(token, request) -> principal | nil`; `nil` → empty 401. No token storage in the gem — bearer lists, DB lookups and IP allowlists live in the host's authorizer.
- **`CallContext#principal`:** external calls arrive in tool handlers as `CallContext(agent: nil, loop: nil, principal: <authorizer's return>)`. Handlers must no longer assume `ctx.agent` / `ctx.loop` are present.
- **`McpInboundSession`** (new migration): one row per external client connection — server name, principal label, `last_used_at`, `terminated_at`. `initialize` issues `Mcp-Session-Id` (honoring `Toolset#on_initialize` minting); requests without the header get `400`, unknown/terminated sessions `404`; `DELETE` terminates the session but keeps the row (a client must not be able to erase its own audit trail). Admin: **Inbound MCP** index/show pages.
- **Inbound observability:** every request that reaches a session writes a loop-less `SolidLoop::Event` (`mcp_inbound_*`, eventable = the inbound session) with the JSON-RPC envelopes and a wire log.
- **Protocol scope (deliberately narrow):** notifications (no `id`) → `202`; batch bodies → `-32600`; malformed JSON → `-32700`; **no SSE** — `GET` → `405` (the Streamable-HTTP no-stream option), POST always answers a single `application/json` response.
- **Prompts DSL on `Mcp::Toolset`:** `prompt "name", description:, arguments: [...] do |args, ctx| ... end` served via `prompts/list` / `prompts/get` on every transport (in-process and mounted); the `prompts` capability is advertised only when prompts are declared. Handler exceptions become `-32603` (prompts have no `isError` shape).
- **MCP client breadth:** `McpClient#list_prompts` / `#get_prompt` / `#list_resources` / `#read_resource` / `#server_capabilities`. Session initialization snapshots the server's capabilities — and, when advertised, the discovered prompts/resources lists — into `McpSession#metadata` (best-effort, with `mcp_list_prompts` / `mcp_list_resources` events); the admin session page shows them.
- **HITL middleware seam:** `ToolContext#skip_execution!` lets policy middleware emit a rejected/expired tool result through the standard response and continuation path without invoking the tool.
- **In-process principals:** `Base#mcp_principal` defaults to the loop subject and is passed to local toolsets through `CallContext#principal`.
- **Per-tool-call idempotency key:** every tool invocation carries `ToolCall#idempotency_key` (`solid_loop:tool_call:<id>`) — exposed to in-process handlers as `CallContext#idempotency_key` and sent to remote MCP servers as `_meta["solidloop/idempotencyKey"]` on the `tools/call` params. `executed_at` cannot cover a crash between a remote side effect and the checkpoint commit; irreversible tools should dedupe on this key (see `docs/guides/mcp_transports.md`).
- **`SolidLoop::Base#sequential_tool_calls?`** (default `false`): opt a specific agent into strict, one-at-a-time tool execution in model order (`def sequential_tool_calls? = true`). The single flag gates emission, the ordering guard and continuation together. Recommended for agents that gate tools on human approval — see _Changed_ below and `docs/guides/tool_middlewares.md`.

#### Changed
- `SolidLoop::Event#loop` is now optional (`loop_id` nullable was already in the schema): inbound MCP events have no loop.
- **Same-turn tool calls now run in parallel by default.** When an assistant turn returns N tool calls, all N `ToolExecutionJob`s are enqueued at once and run concurrently across workers; the earlier strict model-order execution is now opt-in per agent via `sequential_tool_calls?`. Durability is preserved in both modes — execution-token fencing rejects stale-turn jobs and the `executed_at` checkpoint prevents duplicate execution — and the completion gate still queues the next LLM turn only after every result exists (fenced so exactly one job queues it). Per-tool HITL approval is cleanest under sequential mode, where a single call is in flight at a time. **Rollout:** a loop caught mid-turn across the upgrade from an earlier sequential-only build may have only its first call enqueued; a parallel-default worker will not chain the remaining calls, so it can stall with results missing. Drain in-flight tool loops before deploying, or `pause!`/`resume!` an affected loop afterward — `resume!` re-dispatches *every* unresolved call in parallel mode (only the first in sequential mode).

## [0.0.3] - 2026-07-09

#### Removed
- **Native Ruby tools — every tool is now an MCP tool** (see `docs/decisions/mcp-only-tooling.md`):
  - `SolidLoop::Base#tools` and the `FUNCTION_NAME` / `to_tool_spec` conventions for tool classes.
  - The Ruby-tool resolution branch in `ToolMiddlewares::ToolExecution` — one execution path remains: `loop.mcp_tools`.
  - The native merge in `Middlewares::MessageBuilding`; the LLM payload advertises `loop.mcp_tools` only.
  - The unknown-tool feedback message lists the loop's MCP tools only.
- `McpClient#last_response` (Faraday response) — replaced by `McpClient#last_result` (`Mcp::Result`).

#### Migration notes (0.0.2 → 0.0.3)
- Move each native tool class into a `SolidLoop::Mcp::Toolset` and replace `def tools` with an `mcps` entry — full before/after in `docs/decisions/mcp-only-tooling.md`:
  ```ruby
  class TaskTools < SolidLoop::Mcp::Toolset
    server_name "tasks"
    tool "check_task", description: "...", input_schema: { type: "object" } do |args, ctx|
      "Task verified: #{args['path']}"
    end
  end

  class MyAgent < SolidLoop::Base
    def mcps = [ { name: :tasks, toolset: TaskTools } ]
  end
  ```
- Behavior change: exceptions raised inside a tool no longer fail the loop — they return an `isError` tool result the model can self-correct on (standard MCP semantics).
- Toolset schemas live in code, so discovery is free — agents using toolsets should return `true` from `refresh_mcp_tools?` so schemas persisted in `mcp_tools` don't go stale across deploys.

#### Added
- **MCP Transport Port:** `SolidLoop::Mcp::Transport` (a `deliver(payload, session_id:, context:)` port) and `SolidLoop::Mcp::Result` (body, session_id, raw_request, raw_response, status), so MCP servers can be reached over pluggable transports.
- **`Mcp::HttpTransport`:** the Faraday implementation extracted from `McpClient` as the reference adapter; connection-level failures (timeouts, refused connections) are now wrapped in `SolidLoop::McpError`.
- **Transport conformance suite:** RSpec shared examples (`"a solid_loop mcp transport"`) covering session identity, raw request/response presence, protocol vs transport error semantics, and thread safety of concurrent `deliver` calls.
- **`Mcp::Toolset` (in-process MCP server):** the home of former native tools. `server_name` / `tool` DSL (name, description, input_schema, block); `deliver` dispatches `initialize` / `tools/list` / `tools/call` in-process with the JSON boundary preserved (blocks receive string-keyed arguments exactly as over HTTP). String results become text content; Hash results are serialized to JSON text content **and** `structuredContent`; raised exceptions become `isError: true` tool results. Stateless by default; `on_initialize` override mints real session ids.
- **`Mcp::CallContext` (`agent:`, `loop:`):** threaded from `McpSessionInitializer` / `McpToolExecutionService` through the client into every `Transport#deliver`, so in-process toolsets reach domain state without a network hop.
- **`mcps` config entry forms:** `toolset:` (class or instance) and `transport:` (any `Mcp::Transport` object) alongside the existing `url:` sugar; resolved by `Mcp::ClientFactory`. Non-HTTP transports default to `stateless: true`. `required_tools:` is now accepted as the explicit validation list (falls back to `tools:` as before).
- **Tool-name prefixes and collision validation:** `prefix: "search"` advertises tools to the LLM as `search__fetch_url` and strips the prefix before `tools/call` reaches the server. Cross-server tool-name collisions within a loop now fail the loop at session initialization with a message naming the colliding servers — never resolved silently.
- **`session_recovery: :auto | :fail` per server:** `:auto` (default) keeps today's behavior — one transparent re-initialize on session loss; `:fail` fails the tool call loudly instead, for servers where the session is expensive server-side state (e.g. a sandbox container per session).
- **`transport_kind` on `solid_loop_mcp_sessions`** (`http` / `local` / `stdio` / `custom`, default `http`) — added to the init migration during the pre-release schema window and shown in the admin sessions list, session page, and Inspector. The Inspector works over local transports.
- **`Mcp::StdioTransport` (restricted contract):** child-process MCP servers over stdin/stdout with a spawn-per-call lifecycle (spawn → `initialize` handshake → request → graceful shutdown, kill on timeout, all inside one `deliver`). Stateless servers only — the session id is synthetic and implies no server-side continuity; this is a deliberate consequence of the durable-async core. Options: `command:` (argv array, never a shell string), `env:`, `cwd:`, `timeout:` (per call, includes spawn+handshake). stderr is captured into the wire log via the new optional `Result#stderr`; non-JSON stdout lines are kept as diagnostics instead of failing the call.

#### Storage prep
- `events.request_data` / `events.response_data` are now nullable in the init migration — preparation for a future wire-log storage change that will stop persisting these payloads inline.

#### Changed
- **`McpClient` is now a thin protocol layer:** it builds JSON-RPC envelopes and delegates I/O to a transport (`transport:` keyword; defaults to `Mcp::HttpTransport` built from `url`/`token`/`headers`). Public API (`initialize_session`, `list_tools`, `call_tool`) is unchanged.
- **Wire logs decoupled from Faraday:** `McpSessionInitializer` and `McpToolExecutionService` record Events from `Result#raw_request`/`raw_response`/`status`, and `McpClient#wire_log` renders the same data — identical observability for every transport. `McpClient#last_response` (a Faraday response) is replaced by `McpClient#last_result` (an `Mcp::Result`). Event logs no longer include HTTP headers, only the JSON-RPC envelopes and status.
- **`McpClient` raises `McpError` on JSON-RPC protocol-error envelopes** (`{"error": {...}}` with a 2xx status) for `initialize` / `tools/list` / `tools/call` instead of silently returning `[]` or a pretty-printed envelope marked successful. Non-Hash response bodies no longer crash the client; `session_recovery:` is validated eagerly at client construction.

## [0.0.2] - 2026-07-08 (internal milestone — not published to RubyGems)

#### Added
- **Admin Dashboard (Web UI):** Mountable admin area for observing agents in the browser.
  - Dashboard overview plus index/show screens for `Loops`, `Messages`, `ToolCalls`, `Events`, `McpSessions`, and `McpTools`.
  - Query objects (`SolidLoop::Admin::*Query`) encapsulating filtering, ordering, and pagination, with a shared `_pagination` partial.
  - Standardized `admin` layout built on reusable CSS utility classes.
  - Charts rendered from vendored, self-hosted assets (Chart.js + Chartkick) — no external CDN, works offline and under a strict Content-Security-Policy.
- **MCP Inspector:** Interactive tool runner in the admin UI to invoke MCP tools ad‑hoc and replay previous tool calls, streaming results back via Turbo Streams (`run_tool`).
- **Multi-Provider LLM Dialects:** Provider-specific request/response translation so agents can target different backends.
  - `Dialects::Anthropic` — native `/v1/messages` support: system-prompt extraction, `thinking` (reasoning) blocks, `tool_use`/`tool_result` mapping, and tool-result merging.
  - `Dialects::Gemini` and refactored `Dialects::OpenAi`.
  - `LlmUsageParser::Anthropic` for provider-native token/usage telemetry.
- **Live Observability:** `ObserveBroadcastJob` broadcasts newly created messages to a per-loop Turbo Stream channel (gated by `observe_enabled?`) for real-time UI updates.
- **Multi-Rails Testing:** `Appraisal`-based gemfiles for Rails 7.1, 7.2, and 8.1.
- **Test Infrastructure:** Full RSpec suite with per-provider integration specs (agent loops for OpenAI/Anthropic/Gemini, error recovery, legacy XML tool calls), LLM emulators (streaming, Anthropic, Gemini), an MCP emulator, and factories.
- **Coverage Tooling:** `lib/tasks/coverage.rake`, contributor coverage docs, and expanded CI workflow.

#### Changed
- **Improved Tool Error Feedback:**
  - Unknown/unresolvable tool calls now return a structured message listing all available tools (native + MCP) so the model can self-correct.
  - Invalid JSON in tool-call arguments now yields a clear re-prompt with a column pointer to the syntax error, and automatically re-queues an `LlmCompletionJob` so the loop can retry instead of stalling.

## [0.0.1] - 2026-04-12 (internal milestone)
### Initial MVP

#### Added
- **Core Architecture:** `ActiveJob` + `PostgreSQL` foundation for long-lived, autonomous AI agents.
- **Middleware System (Rack-style):**
  - **LLM Middlewares:** Complete pipeline for `LlmCompletionJob` including `ErrorHandling`, `AgentInitialization`, `MessageBuilding`, `EventLogging`, `NetworkCalling`, and `ResponseParsing`.
  - **Tool Middlewares:** Complete pipeline for `ToolExecutionJob` including `ErrorHandling`, `AgentInitialization`, `EventLogging`, `ToolExecution`, and `ResponseCreation`.
- **Pipeline Builder DSL:** Allow Host applications and Agents to dynamically mutate pipelines (`insert_before`, `insert_after`, `use`, `replace`, `delete`).
- **Resiliency:** Robust `ErrorHandling` to catch network timeouts and gracefully fail loops while preserving state and checkpoints in PostgreSQL.
- **Dual Tooling Protocol:**
  - Internal: Native Ruby object method invocation via `allowed_tools`.
  - External: Model Context Protocol (MCP) Streamable HTTP Server integration (`McpClient`).
- **Token Telemetry:** Aggregation and computation of TTFT (Time To First Token), TPS (Tokens Per Second), Prompt caching, and reasoning metadata via `LlmUsageParser`.
- **Event Logging:** Captures raw TCP/IP payloads and MCP interaction states for observability and debugging.
- **Payload Normalization:** Included optional `ToolCallXmlParser` for legacy open-source models generating `<tool_call>` XML blocks (disabled by default).

#### Fixed
- **N+1 Queries:** Added `inverse_of` to associations across `Loop`, `Message`, `ToolCall`, `Event`, `McpSession`, and `McpTool` models to ensure objects are correctly linked in memory during preloading.
