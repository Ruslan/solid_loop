module SolidLoop
  module ToolMiddlewares
    class ToolExecution
      def initialize(app)
        @app = app
      end

      def call(env)
        allowed_tools = env.agent.tools || []

        # 1. Try Ruby Tool
        tool_class_item = allowed_tools.find do |tool_item|
          t_class = tool_item.to_s.constantize
          match_fn = t_class.const_defined?(:FUNCTION_NAME) && t_class::FUNCTION_NAME.underscore == env.tool_call.function_name.underscore
          match_class = t_class.name.split("::").last.underscore == env.tool_call.function_name.underscore
          match_fn || match_class
        end

        if tool_class_item
          start_time = Time.current
          env.result = tool_class_item.to_s.constantize.new.call(env.tool_call)
          env.duration = Time.current - start_time
          env.is_success = true

          env.tool_call.update!(is_success: env.is_success, result: env.result, duration: env.duration)
          env.loop.increment!(:duration_tools, env.duration)

          @app.call(env)
          return
        end

        # 2. Try MCP Tool
        mcp_tool = env.loop.mcp_tools.find_by(name: env.tool_call.function_name)
        if mcp_tool
          execute_mcp_tool(env, mcp_tool)
          @app.call(env)
          return
        end

        env.result = "Error: Tool '#{env.tool_call.function_name}' is not allowed or could not be resolved."
        env.is_success = false
        env.tool_call.update!(is_success: env.is_success, result: env.result)

        @app.call(env)
      end

      private

      def execute_mcp_tool(env, mcp_tool)
        result_hash = mcp_tool.call(
          agent: env.agent,
          arguments: env.tool_call.arguments
        )

        env.result = result_hash[:result]
        env.duration = result_hash[:duration]
        env.is_success = result_hash[:success]

        env.tool_call.update!(
          is_success: env.is_success,
          result: env.result,
          duration: env.duration,
          mcp_session_id: mcp_tool.mcp_session_id
        )

        env.loop.increment!(:duration_tools, env.duration)

        env.metadata[:mcp_request_data] = result_hash[:request_data]
        env.metadata[:mcp_response_data] = result_hash[:response_data]
        env.metadata[:mcp_log] = result_hash[:log]
        env.metadata[:mcp_url] = "mcp://#{mcp_tool.mcp_session.mcp_name}/#{mcp_tool.name}"
      end
    end
  end
end
