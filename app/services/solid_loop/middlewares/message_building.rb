module SolidLoop
  module Middlewares
    class MessageBuilding
      def initialize(app)
        @app = app
      end

      def call(env)
        build_messages(env)
        build_payload(env)

        env.triggering_message&.update!(status: "processing")
        env.loop.update!(status: "running")

        @app.call(env)
      end

      private

      def build_messages(env)
        env.messages = []
        env.triggering_message = nil
        env.messages_text_for_token_estimation = ""

        all_messages = env.loop.messages.where(is_hidden: false).order(:id).includes(:tool_calls)

        # Build tool_call_id -> function_name lookup for tool response messages
        tool_call_name_index = all_messages
          .flat_map { |m| m.tool_calls.sort_by(&:id) }
          .each_with_object({}) { |tc, h| h[tc.tool_call_id] = tc.function_name }

        all_messages.each do |msg|
          m = { role: msg.role, content: msg.content }

          env.messages_text_for_token_estimation += msg.content.to_s + msg.reasoning_content.to_s

          if msg.role == "assistant" && msg.reasoning_content.present?
            # Pass raw reasoning data down to the network layer (adapter)
            # We use internal keys to prevent polluting the standard OpenAI payload
            # The adapter will process and remove these based on its strategies.
            m[:_sl_reasoning] = msg.reasoning_content

            if msg.metadata && msg.metadata["thought_signature"]
              m[:_sl_signature] = msg.metadata["thought_signature"]
            end
          end

          if msg.role == "tool"
            m[:tool_call_id] = msg.tool_call_id
            m[:name] = tool_call_name_index[msg.tool_call_id]
            env.triggering_message = msg
          elsif msg.role == "user"
            env.triggering_message = msg
          elsif msg.role == "assistant" && msg.tool_calls.any?
            m[:tool_calls] = msg.tool_calls.sort_by(&:id).map do |atc|
              {
                id: atc.tool_call_id,
                type: "function",
                function: { name: atc.function_name, arguments: atc.arguments.to_json }
              }
            end
          end

          env.messages << m
        end
      end

      def build_payload(env)
        tools = (env.agent.tools || []).map { |t| t.to_s.constantize.to_tool_spec }
        tools += env.loop.mcp_tools.ordered.map(&:to_tool_spec)

        env.payload = {
          model: env.model_config[:model],
          messages: env.messages,
          stream: !!env.agent.streaming?
        }
        env.payload[:tools] = tools if tools.any?
      end
    end
  end
end
