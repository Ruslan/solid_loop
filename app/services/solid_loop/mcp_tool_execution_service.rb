module SolidLoop
  class McpToolExecutionService
    attr_reader :mcp_tool, :agent, :tool_call, :mcp_config, :session, :client, :retries_count

    def self.call(mcp_tool:, agent:, arguments:, tool_call: nil)
      new(mcp_tool, agent, tool_call: tool_call).call(arguments)
    end

    def initialize(mcp_tool, agent, tool_call: nil)
      @mcp_tool = mcp_tool
      @agent = agent
      @tool_call = tool_call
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
      context = Mcp::CallContext.new(
        agent: agent,
        loop: session.loop,
        principal: agent.mcp_principal,
        idempotency_key: tool_call&.idempotency_key
      )
      Mcp::ClientFactory.client_for(mcp_config, context: context)
    end

    def execute_with_retries(arguments)
      begin
        perform_invocation(arguments)
      rescue SolidLoop::McpSessionInvalidError => e
        # Some servers bind real state to the session id (sandboxes, workspaces);
        # silently swapping such a session mid-loop would destroy that state.
        if session_recovery == :fail
          raise SolidLoop::McpSessionInvalidError,
                "#{e.message}. session_recovery is :fail for '#{session.mcp_name}' — " \
                "not re-initializing; recreate the session explicitly."
        end

        if retries_count.zero?
          recover_session(failed_session_id: session.session_id)
          @retries_count += 1
          retry
        else
          raise e
        end
      end
    end

    # Value is validated eagerly in Mcp::ClientFactory.
    def session_recovery
      (mcp_config[:session_recovery] || :auto).to_sym
    end

    def perform_invocation(arguments)
      result_text = client.call_tool(session.session_id, server_tool_name, arguments, meta: call_meta)
      duration = Time.current - @start_time
      finalize_result(!client.last_tool_error?, result_text, duration)
    end

    # Stable per-ToolCall idempotency key on the wire (MCP `_meta`), so remote
    # servers can dedupe an invocation that is re-delivered after a crash
    # between their side effect and SolidLoop's executed_at checkpoint.
    def call_meta
      return nil unless tool_call

      { "solidloop/idempotencyKey" => tool_call.idempotency_key }
    end

    # Tools are advertised to the LLM under their prefixed name; the server
    # only knows the unprefixed one.
    def server_tool_name
      prefix = mcp_config[:prefix]
      prefix ? mcp_tool.name.delete_prefix("#{prefix}__") : mcp_tool.name
    end

    # Serialize recovery on the McpSession row so two tools that both saw the
    # SAME session go invalid don't each mint a replacement and overwrite each
    # other (only the last id would survive; calls would run against different,
    # orphaned replacements). Under the row lock the first caller replaces the
    # failed id; a later caller finds the id already moved on and ADOPTS the
    # winner instead of forking a second replacement. The row lock is DELIBERATELY
    # held across `client.initialize_session` (a network call) so recovery is
    # truly serialized; it is bounded by the MCP client's Faraday timeout (default
    # 60s) and contention is limited to the two workers sharing this one session row.
    def recover_session(failed_session_id:)
      session.with_lock do
        if session.session_id != failed_session_id
          # Another thread already recovered this exact failed session — adopt
          # its replacement rather than initializing (and overwriting with) our
          # own. `session` is reloaded by with_lock, so session_id is current.
          next
        end

        sid = client.initialize_session
        session.update!(session_id: sid)
      end
    end

    def build_error_result(exception)
      duration = Time.current - @start_time
      result_text = exception.is_a?(SolidLoop::McpError) ? exception.message : "Exception: #{exception.message}"
      finalize_result(false, result_text, duration, exception: exception)
    end

    def finalize_result(success, result_text, duration, exception: nil)
      result = client&.last_result
      # We attempt to capture logs/data even on failure if client was initialized
      request_data = capture_request_data(result)
      response_data = capture_response_data(result, result_text, exception)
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

    def capture_request_data(result)
      result ? result.raw_request : {}
    end

    def capture_response_data(result, result_text, exception)
      if result
        result.raw_response || {}
      else
        { result: result_text, error: exception&.message }.compact
      end
    end
  end
end
