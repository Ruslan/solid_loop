module SolidLoop
  module Mcp
    # The transport port: any object that can deliver a JSON-RPC envelope to an
    # MCP server and return the response. See docs/guides/mcp_transports.md for
    # the full contract (session identity, error semantics, thread-safety,
    # mandatory raw request/response for wire logs).
    module Transport
      # payload    — raw JSON-RPC request Hash ({jsonrpc:, id:, method:, params:})
      # session_id — nil for `initialize`; afterwards whatever initialize returned
      # context    — SolidLoop::Mcp::CallContext (agent:, loop:), may be nil.
      #              HTTP transports typically ignore it (auth travels in
      #              headers); in-process transports may use it to reach
      #              domain state without a network hop.
      # returns    — SolidLoop::Mcp::Result
      def deliver(payload, session_id: nil, context: nil)
        raise NotImplementedError
      end
    end
  end
end
