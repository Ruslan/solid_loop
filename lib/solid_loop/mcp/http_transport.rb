require "faraday"

module SolidLoop
  module Mcp
    # Reference adapter: Streamable-HTTP MCP over Faraday. JSON request/response,
    # `Authorization: Bearer`, `Mcp-Session-Id` header mapped to the port's
    # session_id, custom headers, timeout.
    class HttpTransport
      include Transport

      def initialize(url:, token: nil, timeout: 60, headers: {})
        @url = url
        @token = token
        @timeout = timeout
        @extra_headers = headers
      end

      def deliver(payload, session_id: nil, context: nil)
        response = connection(session_id).post("", payload)

        Result.new(
          body:         response.body,
          session_id:   response.headers["Mcp-Session-Id"],
          raw_request:  payload,
          raw_response: response.body,
          status:       response.status
        )
      rescue Faraday::Error => e
        raise SolidLoop::McpError, "MCP transport error: #{e.class}: #{e.message}"
      end

      private

      def connection(session_id = nil)
        Faraday.new(url: @url) do |f|
          f.request :json
          f.response :json
          f.options.timeout = @timeout
          f.headers = default_headers(session_id)
          f.adapter Faraday.default_adapter
        end
      end

      def default_headers(session_id = nil)
        h = { "Content-Type" => "application/json" }
        h["Authorization"] = "Bearer #{@token}" if @token.present?
        h["Mcp-Session-Id"] = session_id if session_id
        h.merge(@extra_headers)
      end
    end
  end
end
