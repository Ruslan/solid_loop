module SolidLoop
  module ToolMiddlewares
    class EventLogging
      def initialize(app)
        @app = app
      end

      def call(env)
        @app.call(env)

        if env.metadata[:mcp_log].present? || env.metadata[:mcp_request_data].present?
          SolidLoop::Event.create!(
            loop_id: env.loop.id,
            eventable: env.tool_call,
            name: "mcp_tool_call",
            http_method: "POST", # Simplified
            url: env.metadata[:mcp_url],
            request_data: env.metadata[:mcp_request_data],
            response_data: env.metadata[:mcp_response_data],
            duration: env.duration,
            log: env.metadata[:mcp_log]
          )
        end
      end
    end
  end
end
