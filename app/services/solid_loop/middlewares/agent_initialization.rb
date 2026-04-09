module SolidLoop
  module Middlewares
    class AgentInitialization
      def initialize(app)
        @app = app
      end

      def call(env)
        env.agent = env.loop.agent
        env.model_config = env.agent.llm_provider

        SolidLoop::McpSessionInitializer.call(env.loop, env.agent)

        @app.call(env)
      end
    end
  end
end
