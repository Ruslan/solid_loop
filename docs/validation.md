# Validation

What SolidLoop has been run against before a release, and what it has not.

A gem that drives other people's inference budgets should be specific about the
shape of its own evidence, including the gaps. This page is that statement, kept
current per release.

## The automated suite

Unit, integration and request specs run against a PostgreSQL dummy app on Rails
7.1, 7.2 and 8.1 (see [Testing](../README.md#testing)). The LLM and MCP peers
are stubbed by emulators that speak each provider's wire format.

The limit of that is worth saying plainly: **an emulator encodes our own reading
of a provider's wire format.** Where the reading is wrong, the emulator is wrong
in the same direction and the suite stays green. That is exactly what had
happened to the `gemini` dialect before 0.0.5 — it had misread thought parts
since it was written, and every test passed. Emulators catch regressions; they
cannot catch a shared misconception.

## 0.0.5 — local inference, sustained agentic load

Before this release SolidLoop ran as the engine of a private agent application:
batches of loops in parallel, each one a multi-turn coding task using MCP tools,
repeated across many runs. The inference side was entirely local:

| | |
| --- | --- |
| Servers | llama.cpp (`--jinja`, `--kv-unified`) and vLLM |
| Model | Qwen3 27B — GGUF Q6_K on llama.cpp, NVFP4 on vLLM |
| Hardware | 2 × NVIDIA RTX 5060 Ti, tensor-parallel |
| Dialect | `open_ai` (both servers expose an OpenAI-compatible API) |

Local OpenAI-compatible servers are a **stricter** test surface than the hosted
API, which is why this is worth reporting rather than apologising for:

- **They are unforgiving about malformed messages.** After a rejected tool call
  SolidLoop was emitting a tool message with `"name": null`. vLLM ignores it;
  llama.cpp rejects the entire request, and because the offending message stays
  in history the loop then fails on every retry rather than recovering. Hosted
  providers had never surfaced it. Fixed in 0.0.5.
- **Their chat templates are inspectable.** What a dialect sends back can be
  traced to an actual prompt-token count through `/tokenize`, which is how the
  reasoning transport in 0.0.5 was chosen rather than guessed — see
  [reasoning_persistence.md](decisions/reasoning_persistence.md).
- **KV-cache and slot pressure are real and visible**, so context-budget defects
  present as truncated tool-call arguments and traceable server logs instead of
  an opaque 400.

The application's own task results are not part of this claim — those measure
the model, not the gem. What the runs establish about SolidLoop is narrower:
loops ran concurrently to completion, leases and the reaper held across worker
restarts, no turn was silently dropped, and the failures that did occur were
traced to specific defects that now have specs and changelog entries.

## What has not been tested

- **The native `anthropic` and `gemini` dialects have never made a live call.**
  Their payload shapes come from the published API documentation and are covered
  by unit tests and emulators, but no real key has exercised them. 0.0.5 changes
  the default reasoning transport for both to the providers' signed block
  formats, so that untested path is now the default path for those two dialects.
  If you are on `anthropic` or `gemini` and want the pre-0.0.5 behaviour while
  you evaluate, set `reasoning_strategies` to `[:xml]`.
- **Hosted providers were last exercised in 0.0.4**, through the `open_ai`
  dialect against OpenAI- and OpenRouter-served models in a pilot Rails
  application. 0.0.5 has not repeated that run — its provider coverage is the
  local stand above.
- **Scale.** SolidLoop has not been run at a size where Postgres or the job
  backend was the bottleneck, nor over horizons measured in days. The durability
  design ([durable_attempt_lease.md](decisions/durable_attempt_lease.md)) is
  exercised by specs and by deliberate mid-run restarts, not by a long
  production soak.

## Reports are welcome

Running SolidLoop against a provider, model, or scale that is not on this page
is a genuine contribution, whether or not it comes with a patch. Useful in a
report: the dialect and provider, the model, whether reasoning came back and in
which field, and the relevant wire-log rows — `EventLogging` redacts
credentials, including the API key Gemini carries in the URL, so those rows are
safe to paste.

See [CONTRIBUTING.md](../CONTRIBUTING.md).
