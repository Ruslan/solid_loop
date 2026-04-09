# Architectural Decision Record: Why we rejected ruby_llm as an Adapter

**Date:** 2026-03-18  
**Status:** Rejected  
**Context:** Investigated integrating `ruby_llm` (v1.14) as a high-level adapter for the `SolidLoop` gem.

## The Problem
`SolidLoop` is designed around three constraints that every agent step must satisfy:
1. **Persistent:** Stored in the database (`ActiveRecord`).
2. **Asynchronous:** Executed via background workers (`ActiveJob`).
3. **Observable:** Raw wire-level logs available for debugging.

## Why `ruby_llm` Failed to Align

### 1. The "In-Memory Loop" vs. "Database Orchestration"
`ruby_llm` is designed for scripts and CLI tools where speed of development is priority. Its `Chat` object manages its own **in-memory execution loop**:
* **Automatic Execution:** When a model returns a `tool_call`, `ruby_llm` **immediately executes the tool's code** and triggers the next LLM completion in the same process.
* **The conflict:** `SolidLoop` requires that the process **must STOP** after an LLM response. We must persist the `tool_call` to the database and delegate execution to a separate, asynchronous `ActiveJob`. 
* **Risk:** Using an in-memory loop makes the agent fragile—if the process crashes during a tool call, the entire state is lost. `SolidLoop` solves this by making the DB the "source of truth" for every single turn.

### 2. Loss of Observability (Wire Logs)
`SolidLoop` exposes raw Faraday-based HTTP logs via `env.log_buffer`, which is important for production debugging.
* **The conflict:** `ruby_llm` encapsulates Faraday inside a private `Connection` class. It does not allow injecting custom Faraday middleware easily and uses its own rigid logging format.

### 3. Tight Coupling & High Abstraction
`ruby_llm` expects tools to be registered as its own `Tool` objects. `SolidLoop` uses raw OpenAI-compatible JSON schemas (often coming from MCP servers). 
* **The conflict:** Converting between schemas and mocking internal tool objects (`params_schema` errors) added unnecessary complexity and maintenance burden.

## Final Decision
We decided to double down on our **Native Adapter** approach. 

### Benefits of the Native Path:
* Direct use of Faraday gives full control over headers, timeouts, and logs.
* Straightforward integration with the `ActiveRecord` + `ActiveJob` cycle.
* Adding provider-specific payload mapping (e.g. Anthropic, Gemini) is simpler than adapting to a high-level framework's abstractions.

## Reference
See Michael Albada's *Building Applications with AI Agents*: "Regulated domains and complex workflows require fully deterministic, auditable decision logic—black-box neural models (and their rigid wrappers) won't satisfy these needs."
