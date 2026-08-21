# Reasoning Persistence & Feedback Strategies

## 1. The "Reasoning Amnesia" Problem

In multi-turn agentic workflows, Large Language Models (LLMs) generate "Chain of Thought" or "Reasoning" blocks. While these blocks are crucial for the model to arrive at a correct conclusion, most current APIs treat them as **output-only** fields.

**The Issue:**
If the reasoning block from Turn N is not sent back to the model in Turn N+1, the model loses the logical context of its own previous decisions. This often leads to:
*   Repetitive errors.
*   Logical inconsistencies.
*   Loss of plan coherence (the model forgets decisions it just made).

## 2. Multi-Strategy Approach (Array-based)

`SolidLoop` implements a flexible **Reasoning Protocol** to handle the inconsistent landscape of LLM providers. Instead of a single "hack," we use an **array of strategies** configured per agent/model. This allows combining multiple methods to ensure the model receives its thoughts regardless of how strict or fragmented the provider's API is.

### Choosing a default

The default is `nil` on `SolidLoop::Base#reasoning_strategies`, which means "ask
the dialect". `open_ai` answers `["reasoning_content"]`, `anthropic`
`[:anthropic_signed]`, `gemini` `[:gemini_signed]`.

`:xml` was the default for every dialect until 0.0.5, on the reasoning that it
is the shape no provider can strip. That is true and it is also expensive:
welded reasoning is part of the assistant message body, so it is billed as
prompt tokens on every later turn and compounds over a run.

Measured with vLLM's `/tokenize` on the Qwen3 chat template, one six-message
conversation:

```
<think> welded into content                1438 tokens
reasoning_content field                     108
reasoning omitted entirely                  108
```

`reasoning_content` and omitting the reasoning altogether cost the same, because
that template drops the field from history — which is what Qwen3's own guidance
asks for ("historical model output should only include the final output part").

That equality has to be read carefully: the two encodings are not the same
request written differently. Welding puts the old thoughts back in front of the
model as ordinary text; the field, on this template, does not. Choosing the
field is therefore a decision to stop replaying reasoning on this model family,
which is what its authors recommend — not a free compression. The saving is
large: a long agent loop can end up spending a large fraction of its context
window on repacked reasoning. Whether a given model does better with or without
its old thoughts is a question for a run, not for a token count.

This is why the choice belongs to the dialect rather than to one global default.
Each one now answers with the shape its provider actually has a slot for:
`"reasoning_content"` on `open_ai`, `:anthropic_signed` on `anthropic`,
`:gemini_signed` on `gemini`.

The two signed shapes carry a provider-issued signature that is verified when
the reasoning comes back — that is what makes a replayed thought provably the
model's own instead of ordinary text that has to be re-billed. They are
therefore all-or-nothing: a message with no captured signature sends **no
reasoning**, because the alternative is a block the provider rejects. Loops that
ran before the dialects started storing signatures lose their old thoughts on
the next turn. That is the intended trade — the alternative was leaving both
dialects on the shape that costs 13× the tokens. A host that would rather keep
the text can write `[:anthropic_signed, :xml]`: the `:xml` fallback fires
exactly when the signed strategy could not.

The measurement is template-specific. Another chat template may render
`reasoning_content` into the prompt instead of dropping it, in which case the
token saving disappears (the cleaner wire shape does not). Re-run the three-way
comparison against a new model before assuming it carries over.

### Supported Strategies:

*   **`:xml` (The DeepSeek/Reliability Standard):**
    Wraps the reasoning content in `<think>...</think>` tags and prepends it to the main `content` string. This is the most robust method as it bypasses API field stripping — and the most expensive, since the wrapped text becomes part of the message body and is billed as prompt tokens on every later turn. Reach for it when the provider strips fields, not by default.
    *Note: In `SolidLoop`, this is a "Smart" strategy. It will automatically suppress itself if a native strategy (like `:gemini_signed`) is also present, avoiding redundant context.*
*   **`:xml!` (Forced XML):**
    Same as `:xml`, but **ignores** native strategy suppression. Use this if you want to ensure thoughts are visible in the main context even if the provider supports native fields.
*   **`:gemini_signed` (The Google Standard):**
    Sends the thought back as a Gemini part — `{ thought: true, text: "...", thoughtSignature: "..." }`. Note that `thought` is a **boolean flag** on the part and the summary text lives in `text`, the same key an ordinary answer uses; the signature rides on a part too (the thought part, or the `functionCall` part on a tool-calling turn), never on the candidate. Drops the reasoning when no signature was captured.
*   **`:anthropic_signed` (The Anthropic Standard):**
    Sends the thought back as a `{ type: "thinking", thinking: "...", signature: "..." }` content block, first in the assistant message's content array. Anthropic verifies the signature, so this drops the reasoning when none was captured.
*   **`"field_name"` (Explicit Mapping):**
    Allows copying the reasoning content into a specific JSON key (e.g., `"reasoning_content"`, `"thought"`, or `"internal_thinking"`) to satisfy various provider requirements (OpenRouter, vLLM, Groq).

### Example Combinations:

*   **`nil` (the default)**: Let the dialect choose — `"reasoning_content"` on `open_ai`, `:anthropic_signed` on `anthropic`, `:gemini_signed` on `gemini`.
*   **`[:xml]`**: Maximum reliability for DeepSeek or OpenRouter (when field stripping is suspected), at full prompt-token price.
*   **`["reasoning", "reasoning_content"]`**: Populating multiple fields in parallel — useful when the provider's accepted field name is uncertain.
*   **`[:gemini_signed, "thought", "reasoning_content"]`**: A comprehensive strategy for Gemini-compatible providers that might also look for OpenAI-style fields.
*   **`[:anthropic_signed, :xml]`**: Signed blocks where a signature exists, welded `<think>` where one does not — the `:xml` fallback fires only when the signed strategy could not.
*   **`[]` (Empty Array)**: Standard for OpenAI o1/o3 (reasoning is stripped to avoid 400 errors).

## 3. The Reasoning Verifier *(not implemented)*

To ensure an agent is actually "hearing its own thoughts," a **Reasoning Verification Test** can be written:

1.  **Inject a Secret:** Create a mock Turn 1 where the `reasoning` block contains a specific "Thought Secret" (e.g., *"The hidden password is 'SOLID-TANK'"*), while the `content` is generic.
2.  **Ask for Recall:** In Turn 2, ask the model: *"What was the hidden password you were thinking about in the previous step?"*.
3.  **Validate Strategy:**
    *   If the model answers correctly, the current `reasoning_strategies` are working.
    *   If it fails, the provider is stripping the thoughts, and a more aggressive strategy (like `:xml`) is required.

Worth doing — it would give a cheap, repeatable way to verify that `ReasoningPacker` is actually working end-to-end with a given provider/strategy combination, rather than assuming it does.

## 4. Measuring the Cost

`ReasoningPacker.pack_all` reports what each request's prompt is carrying, and
the adapter stamps it onto the assistant message that request produced:

```ruby
message.metadata["reasoning_carried"]
# => { "messages" => 6, "chars" => 84616, "inline_chars" => 84616, "tokens_est" => 21154 }
```

`chars` is everything sent back in any shape; `inline_chars` is only the part
welded into `content`, which every provider bills. Without it the cost has to be
reconstructed from message lengths after the fact, which is how a loop reaches
its window ceiling without anyone seeing why. codex tracks the same number for
the same reason (`context_manager/history.rs` sums the tokens of every reasoning
item before the last user message).

## 5. Why There Is No Trimming Strategy

The obvious way to bound a growing context is to stop resending old reasoning —
keep the newest `n` turns, drop the rest. SolidLoop deliberately offers no such
strategy, because it is a trap.

A prefix cache exists because turn N's prompt is turn N-1's plus a new tail: the
server re-uses the KV of everything before it and prefills only the tail. A
sliding retained window rewrites the *middle* of the prompt instead — the
message that ages out changes, the prompt diverges at its position, and
everything after it is prefilled again, every turn. Measured on llama.cpp
(Qwen3.8-27B Q6_K, prefix caching on), an 8-step agent chain:

| strategy | prompt | fresh/turn | prefill/turn | cached/turn |
|---|---|---|---|---|
| full reasoning | 4667 | 576 | 910 ms | 4091 |
| newest 2 turns | 1541 | 1503 | 1847 ms | 38 |
| send none | 499 | 59 | 500 ms | 440 |

Trimming is not the problem; *sliding* is. The trimmed run costs twice the
prefill of the untrimmed history it was meant to be cheaper than, and degrades
the model's context as well — the worst of both. Both stable rules keep the
cache: with the full history each reasoning block is prefilled exactly once,
ever; with none, no block is.

Neither reference harness trims per turn. codex keeps reasoning whole and only
*accounts* for it (`get_non_last_reasoning_items_tokens()` counts the items
before the last instruction boundary for estimation, and removes nothing); its
boundaries move only when a user message arrives. opencode compacts on overflow
(`session/compaction.ts`, `PRUNE_MINIMUM = 20_000`, `PRUNE_PROTECT = 40_000`):
one pass that summarises the old history into a single assistant message and
keeps a recent tail within a budget, after which the prompt is monotonically
extending again. The Qwen3 GGUF chat template encodes the same instinct — its
`preserve_thinking` flag cuts only before `ns.last_query_index`, a user-turn
boundary, never per turn.

**Compaction is the missing piece**, and it is bigger than a strategy symbol: it
needs a summariser, a checkpoint message kind, and a rule for when to fire.
Until it exists, the two supported positions are "carry the reasoning and let
the prefix cache pay for it" and "send none".

## 6. Data Storage

*   **Reasoning Text:** Stored in the `reasoning_content` column of `solid_loop_messages`.
*   **Signatures & Metadata:** Stored in the `metadata` JSONB column. This ensures we can support future tokens like `thought_signature` without schema migrations.
