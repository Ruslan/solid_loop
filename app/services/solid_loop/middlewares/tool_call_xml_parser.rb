module SolidLoop
  module Middlewares
    class ToolCallXmlParser
      def initialize(app)
        @app = app
      end

      def call(env)
        # 1. Let the downstream pipeline run (ResponseParsing)
        @app.call(env)

        # 2. On the way back up, ResponseParsing has already created the message.
        # We check if there's a message, if it has content, and NO tool calls.
        msg = env.assistant_message
        return unless msg && msg.content.present? && msg.tool_calls.empty?

        extracted = extract_from_legacy_xml(msg.content, env.payload[:model])

        if extracted.any?
          # Revert the loop status to active since we found tool calls
          env.loop.update!(status: "running") if env.loop.completed?

          # Save raw JSON representation just in case it's needed
          msg.update!(tool_calls_raw: extracted)

          extracted.each do |tc|
            begin
              args = JSON.parse(tc.dig("function", "arguments") || "{}")
              atc = msg.tool_calls.create!(
                tool_call_id: tc["id"],
                function_name: tc.dig("function", "name"),
                arguments: args
              )
              SolidLoop::ToolExecutionJob.perform_later(atc.id)
            rescue JSON::ParserError => e
              error_msg = "Invalid JSON in tool call arguments: #{e.message}. Raw: #{tc.dig('function', 'arguments')}"
              Rails.logger.error error_msg
              env.loop.messages.create!(
                role: "tool",
                tool_call_id: tc["id"],
                content: error_msg,
                status: "success"
              )
            end
          end
        end
      end

      private

      def extract_from_legacy_xml(content, model_name)
        tool_calls = []

        content.scan(/<tool_call>(.*?)<\/tool_call>/m).each do |match|
          begin
            tc_data = JSON.parse(match[0].strip)
            tool_calls << {
              "id" => "xml_#{SecureRandom.hex(4)}",
              "type" => "function",
              "function" => { "name" => tc_data["name"], "arguments" => tc_data["arguments"].to_json }
            }
          rescue JSON::ParserError
            next
          end
        end

        tool_calls.uniq! { |tc| tc.dig("function", "name") + tc.dig("function", "arguments").to_s }

        if tool_calls.empty? && model_name&.downcase&.include?("deepseek")
          content.scan(/```json\n(.*?)\n```/m).each do |match|
            begin
              tc_data = JSON.parse(match[0].strip)
              if tc_data["action"] && tc_data["action_input"]
                tool_calls << {
                  "id" => "json_#{SecureRandom.hex(4)}",
                  "type" => "function",
                  "function" => { "name" => tc_data["action"], "arguments" => tc_data["action_input"].to_json }
                }
              end
            rescue JSON::ParserError
              next
            end
          end
        end

        tool_calls
      end
    end
  end
end
