require "solid_loop/mcp"

module SolidLoop
  class McpError < StandardError; end
  class McpSessionInvalidError < McpError; end
  class McpToolError < McpError; end

  # Thin MCP protocol layer: builds JSON-RPC envelopes and delegates I/O to a
  # transport implementing SolidLoop::Mcp::Transport. Defaults to
  # Mcp::HttpTransport built from the url/token/headers keywords.
  class McpClient
    attr_reader :last_result, :transport

    def initialize(url = nil, token: nil, timeout: 60, headers: {}, initialize_params: {}, stateless: false, transport: nil, context: nil)
      @initialize_params = initialize_params
      @stateless = stateless
      @transport = transport || Mcp::HttpTransport.new(url: url, token: token, timeout: timeout, headers: headers)
      @context = context
      @last_result = nil
    end

    def wire_log
      return "No response captured" unless last_result

      lines = [
        "request: #{pretty_json(last_result.raw_request)}",
        "status: #{last_result.status}",
        "response: #{pretty_json(last_result.raw_response)}"
      ]
      lines << "stderr: #{last_result.stderr}" if last_result.stderr.present?
      lines.join("\n")
    end

    def initialize_session
      base_params = {
        protocolVersion: "2024-11-05",
        capabilities:    {},
        clientInfo:      { name: "solid_loop", version: SolidLoop::VERSION }
      }

      deliver(envelope("initialize", base_params.deep_merge(@initialize_params)))

      unless success?
        raise McpError, "Failed to initialize MCP session: #{last_result.status} #{body_string}"
      end
      if (error = protocol_error)
        raise McpError, "Failed to initialize MCP session: #{error.to_json}"
      end

      last_result.session_id || stateless_session_id
    end

    def list_tools(session_id)
      deliver(envelope("tools/list", {}), session_id: session_id)
      validate_result!(session_id)

      body_hash.dig("result", "tools") || []
    end

    # meta: optional MCP `_meta` hash for the tools/call params (e.g. the
    # per-ToolCall idempotency key under "solidloop/idempotencyKey").
    def call_tool(session_id, name, arguments, meta: nil)
      params = { name: name, arguments: arguments }
      params[:_meta] = meta if meta.present?

      deliver(envelope("tools/call", params), session_id: session_id)
      validate_result!(session_id)

      process_tool_result(last_result.body)
    end

    # Capabilities advertised by the server in the last initialize response.
    # Meaningful right after initialize_session.
    def server_capabilities
      body_hash.dig("result", "capabilities") || {}
    end

    def last_tool_error?
      body_hash.dig("result", "isError") == true
    end

    def list_prompts(session_id)
      deliver(envelope("prompts/list", {}), session_id: session_id)
      validate_result!(session_id)

      body_hash.dig("result", "prompts") || []
    end

    # Returns the MCP prompt result: { "description" => ..., "messages" => [...] }.
    def get_prompt(session_id, name, arguments = {})
      deliver(envelope("prompts/get", { name: name, arguments: arguments }), session_id: session_id)
      validate_result!(session_id)

      body_hash["result"] || {}
    end

    def list_resources(session_id)
      deliver(envelope("resources/list", {}), session_id: session_id)
      validate_result!(session_id)

      body_hash.dig("result", "resources") || []
    end

    # Returns the MCP resource contents array (text and/or blob entries).
    def read_resource(session_id, uri)
      deliver(envelope("resources/read", { uri: uri }), session_id: session_id)
      validate_result!(session_id)

      body_hash.dig("result", "contents") || []
    end

    private

    # Resets last_result first so a transport-level raise never leaves the
    # previous call's result behind — Events would record the wrong envelope.
    def deliver(payload, session_id: nil)
      @last_result = nil
      @last_result = transport.deliver(payload, session_id: session_id, context: @context)
    end

    def envelope(method, params)
      { jsonrpc: "2.0", id: SecureRandom.uuid, method: method, params: params }
    end

    def success?
      (200..299).cover?(last_result.status)
    end

    def validate_result!(session_id)
      unless success?
        if [ 401, 404 ].include?(last_result.status)
          raise McpSessionInvalidError, "Session #{session_id} is invalid"
        end

        raise McpError, "MCP Error (HTTP #{last_result.status}): #{body_string}"
      end

      if (error = protocol_error)
        raise McpError, "MCP protocol error #{error['code']}: #{error['message']}"
      end
    end

    def protocol_error
      error = body_hash["error"]
      error.is_a?(Hash) ? error : nil
    end

    def body_hash
      last_result.body.is_a?(Hash) ? last_result.body : {}
    end

    def body_string
      body = last_result.body
      body.is_a?(Hash) ? body.to_json : body.to_s
    end

    def stateless_session_id
      raise McpError, "Mcp-Session-Id header missing in response" unless @stateless
      SecureRandom.uuid
    end

    def pretty_json(payload)
      payload.is_a?(String) ? payload : JSON.pretty_generate(payload)
    end

    def process_tool_result(body)
      content = body.is_a?(Hash) ? body.dig("result", "content") : nil
      if content.is_a?(Array)
        texts = content.select { |item| item["type"] == "text" }.map { |item| item["text"] }
        texts.join("\n")
      else
        body.is_a?(Hash) ? JSON.pretty_generate(body) : body.to_s
      end
    end
  end
end
