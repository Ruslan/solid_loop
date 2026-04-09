module SolidLoop
  class McpToolExecutionService
    attr_reader :mcp_tool, :agent, :mcp_config, :session, :client, :retries_count

    def self.call(mcp_tool:, agent:, arguments:)
      new(mcp_tool, agent).call(arguments)
    end

    def initialize(mcp_tool, agent)
      @mcp_tool = mcp_tool
      @agent = agent
      @session = mcp_tool.mcp_session
      @mcp_config = agent.mcps.find { |c| c[:name].to_s == @session&.mcp_name }
      @retries_count = 0
    end

    def call(arguments)
      @start_time = Time.current
      validate_context!
      @client = create_client
      execute_with_retries(arguments)
    rescue => e
      build_error_result(e)
    end

    private

    def validate_context!
      unless mcp_config && session
        raise SolidLoop::McpError, "Error: MCP configuration or session for '#{session&.mcp_name}' missing."
      end
    end

    def create_client
      SolidLoop::McpClient.new(
        mcp_config[:url],
        token:   mcp_config[:api_token] || ENV["MCP_API_TOKEN"],
        headers: mcp_config[:custom_headers] || {}
      )
    end

    def execute_with_retries(arguments)
      begin
        perform_invocation(arguments)
      rescue SolidLoop::McpSessionInvalidError => e
        if retries_count.zero?
          recover_session
          @retries_count += 1
          retry
        else
          raise e
        end
      end
    end

    def perform_invocation(arguments)
      result_text = client.call_tool(session.session_id, mcp_tool.name, arguments)
      build_success_result(result_text)
    end

    def recover_session
      sid = client.initialize_session
      session.update!(session_id: sid)
    end

    def build_success_result(result_text)
      duration = Time.current - @start_time
      finalize_result(true, result_text, duration)
    end

    def build_error_result(exception)
      duration = Time.current - @start_time
      result_text = exception.is_a?(SolidLoop::McpError) ? exception.message : "Exception: #{exception.message}"
      finalize_result(false, result_text, duration, exception: exception)
    end

    def finalize_result(success, result_text, duration, exception: nil)
      resp = client&.last_response
      # We attempt to capture logs/data even on failure if client was initialized
      request_data = capture_request_data(resp)
      response_data = capture_response_data(resp, result_text, exception)
      log_text = client&.wire_log || "No response captured"

      {
        success: success,
        result: result_text,
        duration: duration,
        log: log_text,
        request_data: request_data,
        response_data: response_data,
        retries_count: retries_count
      }
    end

    def capture_request_data(resp)
      return {} unless resp
      JSON.parse(resp.env.request_body) rescue resp.env.request_body
    end

    def capture_response_data(resp, result_text, exception)
      if resp
        resp.body.is_a?(Hash) ? resp.body : (JSON.parse(resp.body) rescue resp.body)
      else
        { result: result_text, error: exception&.message }.compact
      end
    end
  end
end
