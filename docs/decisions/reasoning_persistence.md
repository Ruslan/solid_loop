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

### Supported Strategies:

*   **`:xml` (The DeepSeek/Reliability Standard):**
    Wraps the reasoning content in `<think>...</think>` tags and prepends it to the main `content` string. This is the most robust method as it bypasses API field stripping.
    *Note: In `SolidLoop`, this is a "Smart" strategy. It will automatically suppress itself if a native strategy (like `:gemini_signed`) is also present, avoiding redundant context.*
*   **`:xml!` (Forced XML):**
    Same as `:xml`, but **ignores** native strategy suppression. Use this if you want to ensure thoughts are visible in the main context even if the provider supports native fields.
*   **`:gemini_signed` (The Google Standard):**
    Passes both the `thought` text and the `thought_signature` (stored in JSONB metadata) back in specific fields required by Gemini 2.0+ for multi-turn reasoning.
*   **`"field_name"` (Explicit Mapping):**
    Allows copying the reasoning content into a specific JSON key (e.g., `"reasoning_content"`, `"thought"`, or `"internal_thinking"`) to satisfy various provider requirements (OpenRouter, vLLM, Groq).

### Example Combinations:

*   **`[:xml]`**: Maximum reliability for DeepSeek or OpenRouter (when field stripping is suspected).
*   **`["reasoning", "reasoning_content"]`**: Populating multiple fields in parallel — useful when the provider's accepted field name is uncertain.
*   **`[:gemini_signed, "thought", "reasoning_content"]`**: A comprehensive strategy for Gemini-compatible providers that might also look for OpenAI-style fields.
*   **`[]` (Empty Array)**: Standard for OpenAI o1/o3 (reasoning is stripped to avoid 400 errors).

## 3. The Reasoning Verifier *(not implemented)*

To ensure an agent is actually "hearing its own thoughts," a **Reasoning Verification Test** can be written:

1.  **Inject a Secret:** Create a mock Turn 1 where the `reasoning` block contains a specific "Thought Secret" (e.g., *"The hidden password is 'SOLID-TANK'"*), while the `content` is generic.
2.  **Ask for Recall:** In Turn 2, ask the model: *"What was the hidden password you were thinking about in the previous step?"*.
3.  **Validate Strategy:**
    *   If the model answers correctly, the current `reasoning_strategies` are working.
    *   If it fails, the provider is stripping the thoughts, and a more aggressive strategy (like `:xml`) is required.

Worth doing — it would give a cheap, repeatable way to verify that `ReasoningPacker` is actually working end-to-end with a given provider/strategy combination, rather than assuming it does.

## 4. Data Storage

*   **Reasoning Text:** Stored in the `reasoning_content` column of `solid_loop_messages`.
*   **Signatures & Metadata:** Stored in the `metadata` JSONB column. This ensures we can support future tokens like `thought_signature` without schema migrations.
