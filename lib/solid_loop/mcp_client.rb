require "faraday"
require "stringio"
require "logger"

module SolidLoop
  class McpError < StandardError; end
  class McpSessionInvalidError < McpError; end
  class McpToolError < McpError; end

  class McpClient
    attr_reader :last_response

    def initialize(url, token: nil, timeout: 60, headers: {}, initialize_params: {}, stateless: false)
      @url = url
      @token = token
      @timeout = timeout
      @extra_headers = headers
      @initialize_params = initialize_params
      @stateless = stateless
      @last_response = nil
    end

    def connection(session_id = nil)
      @log_buffer = StringIO.new
      logger = Logger.new(@log_buffer)
      logger.formatter = proc { |_severity, _datetime, _progname, msg| "#{msg}\n" }

      Faraday.new(url: @url) do |f|
        f.request :json
        f.response :json
        f.response :logger, logger, bodies: { request: true, response: true }, headers: true
        f.options.timeout = @timeout
        f.headers = default_headers(session_id)
        f.adapter Faraday.default_adapter
      end
    end

    def wire_log
      log = @log_buffer&.string || "No response captured"
      log.gsub(/Authorization: .*?$/i, "Authorization: [REDACTED]")
    end

    def initialize_session
      base_params = {
        protocolVersion: "2024-11-05",
        capabilities:    {},
        clientInfo:      { name: "solid_loop", version: SolidLoop::VERSION }
      }

      payload = {
        jsonrpc: "2.0",
        id:      SecureRandom.uuid,
        method:  "initialize",
        params:  base_params.deep_merge(@initialize_params)
      }

      @last_response = connection.post("", payload, default_headers)

      if @last_response.success?
        @last_response.headers["Mcp-Session-Id"] || stateless_session_id
      else
        raise McpError, "Failed to initialize MCP session: #{@last_response.status} #{@last_response.body}"
      end
    end

    def list_tools(session_id)
      payload = {
        jsonrpc: "2.0",
        id: SecureRandom.uuid,
        method: "tools/list",
        params: {}
      }

      @last_response = connection(session_id).post("", payload)

      if @last_response.success?
        @last_response.body.dig("result", "tools") || []
      else
        handle_error_response(@last_response)
      end
    end

    def call_tool(session_id, name, arguments)
      payload = {
        jsonrpc: "2.0",
        id: SecureRandom.uuid,
        method: "tools/call",
        params: {
          name: name,
          arguments: arguments
        }
      }

      @last_response = connection(session_id).post("", payload)

      if @last_response.success?
        process_tool_result(@last_response.body)
      else
        handle_error_response(@last_response)
      end
    end

    private

    def handle_error_response(response)
      body_str = response.body.is_a?(Hash) ? response.body.to_json : response.body.to_s

      if response.status == 401
        raise McpSessionInvalidError, "Session #{response.env.request_headers['Mcp-Session-Id']} is invalid"
      end

      raise McpError, "MCP Error (HTTP #{response.status}): #{body_str}"
    end

    def stateless_session_id
      raise McpError, "Mcp-Session-Id header missing in response" unless @stateless
      SecureRandom.uuid
    end

    def default_headers(session_id = nil)
      h = { "Content-Type" => "application/json" }
      h["Authorization"] = "Bearer #{@token}" if @token.present?
      h["Mcp-Session-Id"] = session_id if session_id
      h.merge(@extra_headers)
    end

    def process_tool_result(body)
      content = body.dig("result", "content")
      if content.is_a?(Array)
        texts = content.select { |item| item["type"] == "text" }.map { |item| item["text"] }
        texts.join("\n")
      else
        JSON.pretty_generate(body)
      end
    end
  end
end
