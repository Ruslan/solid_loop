# SolidLoop Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.0.1] - 2026-03-08
### Initial Release (MVP)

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
