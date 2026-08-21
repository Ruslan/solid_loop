# LLM Dialects in SolidLoop

## 1. Concept

While the `Adapter` handles the **Network Transport** (Faraday, Logging, SSE), the `Dialect` handles the **Language of the Model**. 

Each LLM provider (OpenAI, Gemini, Anthropic) has its own JSON structure for requests and responses. Instead of embedding `if/else` blocks in the adapter, `SolidLoop` uses Dialects to map the internal standard to each provider's specific format.

## 2. Default Dialects

### `SolidLoop::Dialects::OpenAi` (Default)
The standard engine for OpenAI, Ollama, vLLM, and most OpenAI-compatible APIs.
*   **URL:** `/v1/chat/completions`
*   **Payload:** Standard `messages` and `tools` arrays.
*   **Parsing:** Looks for data in `choices[0].message`.

### `SolidLoop::Dialects::Gemini`
A native dialect for Google Gemini (AI Studio / Vertex AI).
*   **URL:** `/v1beta/models/...`
*   **Payload:** Translates OpenAI-style messages to Gemini's `contents/parts` format.
*   **Roles:** Automatically maps `assistant` role to `model`.
*   **Parsing:** Extracts data from Gemini's specific candidate structure and handles `thought_signature`.

## 3. Configuration in Agents

An agent defines its preferred adapter and dialect through methods. This allows the same adapter (e.g., `Native`) to speak different languages.

```ruby
class MyCustomAgent < SolidLoop::Base
  # Which network engine to use
  def llm_adapter_name
    :native
  end

  # Which JSON dialect to speak
  def llm_dialect_name
    :gemini
  end

  # How to return thoughts to the model
  def reasoning_strategies
    [:gemini_signed, "reasoning_content"]
  end
end
```

## 4. Dialect Interface

A Dialect object must implement the following methods to be compatible with the `Native` adapter:

1.  **`completion_url(base_url)`**: Returns the specific API endpoint.
2.  **`render_payload(universal_payload)`**: (Optional) Transforms the payload before sending.
3.  **`apply_reasoning_strategies!(messages, strategies)`**: Formats message history according to the [Reasoning Protocol](../decisions/reasoning_persistence.md). A `strategies` of `nil` means the agent left the choice to the dialect — substitute your own `default_reasoning_strategies`. Return the carry report from `ReasoningPacker.pack_all`; the adapter stamps it onto the message as `metadata["reasoning_carried"]`.
4.  **`extract_message_data(raw_json)`**: Extracts content and tools from a streaming chunk or partial response.
5.  **`normalize_response(raw_json)`**: Converts a full API response into the SolidLoop universal format (including token usage and metadata).
