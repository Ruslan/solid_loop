module SolidLoop
  module ToolMiddlewares
    class AgentInitialization
      def initialize(app)
        @app = app
      end

      def call(env)
        env.agent = env.loop.agent

        SolidLoop::McpSessionInitializer.call(env.loop, env.agent)

        @app.call(env)
      end
    end
  end
end
