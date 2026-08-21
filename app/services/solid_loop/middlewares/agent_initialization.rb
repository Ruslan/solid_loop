module SolidLoop
  module Middlewares
    class AgentInitialization
      def initialize(app)
        @app = app
      end

      def call(env)
        env.agent = env.loop.agent
        env.model_config = env.agent.llm_provider

        check_limits!(env.loop, env.agent)

        SolidLoop::McpSessionInitializer.call(env.loop, env.agent, execution_token: env.execution_token)

        @app.call(env)
      end

      private

      def check_limits!(loop, agent)
        checks = {
          max_steps:    loop.step_count >= agent.max_steps,
          max_total_tokens: loop.tokens_total >= agent.max_total_tokens,
          max_cost:     loop.cost >= agent.max_cost.to_d,
          max_duration: loop.work_duration >= agent.max_duration.to_i
        }

        violated = checks.select { |_, hit| hit }
        return if violated.empty?

        reason = violated.keys.map(&:to_s).join(", ")
        raise SolidLoop::LimitExceededError, "Safety limit hit: #{reason}"
      end
    end
  end
end
