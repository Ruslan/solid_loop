module SolidLoop
  module Mcp
    # Caller identity handed to Transport#deliver. HTTP transports typically
    # ignore it (auth travels in headers); in-process transports use it to
    # reach domain state without a network hop.
    #
    # Two caller shapes (see docs/decisions/mcp-server.md):
    #   in-process agent      — agent/loop set, principal from Base#mcp_principal
    #   external via Server   — agent/loop nil, principal = authorizer's return
    # Handlers must not assume agent/loop are present.
    #
    # idempotency_key: stable per-ToolCall key for tools/call dispatches (nil
    # for non-tool traffic such as initialize/list). It also travels on the
    # wire as `_meta["solidloop/idempotencyKey"]`; handlers of irreversible
    # tools should dedupe on it because a crash between a remote side effect
    # and SolidLoop's executed_at checkpoint can re-deliver the invocation.
    CallContext = Struct.new(:agent, :loop, :principal, :idempotency_key, keyword_init: true)
  end
end
