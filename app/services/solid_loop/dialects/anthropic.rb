# frozen_string_literal: true

module SolidLoop
  module Dialects
    class Anthropic
      def completion_url(base_url)
        base_url.to_s.gsub(/\/+$/, "") + "/v1/messages"
      end

      def auth_headers(api_token)
        h = { "anthropic-version" => "2023-06-01" }
        h["x-api-key"] = api_token if api_token.present?
        h
      end

      def apply_reasoning_strategies!(messages, strategies)
        return unless messages.is_a?(Array)

        filtered = strategies.reject { |s| s == :gemini_signed }
        messages.each do |msg|
          SolidLoop::Dialects::ReasoningPacker.pack(msg, filtered)
        end
      end

      def render_payload(payload)
        messages = payload[:messages] || []

        # Extract system message — Anthropic puts it outside messages array
        system_msg = messages.find { |m| m[:role] == "system" }
        non_system  = messages.reject { |m| m[:role] == "system" }

        anthropic_payload = {
          model:      payload[:model],
          max_tokens: payload[:max_tokens] || 8096,
          messages:   merge_tool_results(non_system.map { |m| map_message(m) })
        }.compact

        anthropic_payload[:system]      = system_msg[:content] if system_msg
        anthropic_payload[:temperature] = payload[:temperature] if payload[:temperature]

        if payload[:tools]&.any?
          anthropic_payload[:tools] = payload[:tools].map { |t| map_tool(t) }
        end

        anthropic_payload
      end

      def extract_message_data(data)
        content_blocks = data["content"] || []

        text_block    = content_blocks.find { |b| b["type"] == "text" }
        thinking_block = content_blocks.find { |b| b["type"] == "thinking" }
        tool_blocks   = content_blocks.select { |b| b["type"] == "tool_use" }

        {
          content:    text_block&.dig("text"),
          reasoning:  thinking_block&.dig("thinking"),
          tool_calls: map_tool_calls(tool_blocks)
        }
      end

      def normalize_response(data, fallback_text: "", fallback_messages_text: "")
        res = extract_message_data(data)

        usage_data =
          if data["usage"].is_a?(Hash)
            SolidLoop::LlmUsageParser::Anthropic.call(data["usage"])
          else
            SolidLoop::LlmUsageParser.estimate(fallback_text, fallback_messages_text)
          end

        {
          content:    res[:content],
          reasoning:  res[:reasoning],
          tool_calls: res[:tool_calls],
          usage:      usage_data,
          metadata:   { "model" => data["model"].presence }.compact
        }
      end

      private

      def map_message(m)
        case m[:role]
        when "tool"
          # Tool result → Anthropic user message with tool_result block
          {
            role:    "user",
            content: [{
              type:        "tool_result",
              tool_use_id: m[:tool_call_id] || m[:id],
              content:     m[:content].to_s
            }]
          }
        when "assistant"
          content = []
          content << { type: "thinking", thinking: m[:_sl_reasoning] } if m[:_sl_reasoning].present?
          content << { type: "text", text: m[:content] }               if m[:content].present?

          if m[:tool_calls].present?
            m[:tool_calls].each do |tc|
              args = tc.dig(:function, :arguments)
              args = args.is_a?(String) ? (JSON.parse(args) rescue args) : args
              content << {
                type:  "tool_use",
                id:    tc[:id],
                name:  tc.dig(:function, :name),
                input: args || {}
              }
            end
          end

          { role: "assistant", content: content }
        else
          # user message — simple string content
          { role: m[:role], content: m[:content].to_s }
        end
      end

      def merge_tool_results(messages)
        messages.each_with_object([]) do |msg, result|
          if tool_result_message?(msg) && tool_result_message?(result.last)
            result.last[:content].concat(msg[:content])
          else
            result << msg
          end
        end
      end

      def tool_result_message?(msg)
        return false unless msg
        msg[:role] == "user" &&
          msg[:content].is_a?(Array) &&
          msg[:content].all? { |b| b[:type] == "tool_result" }
      end

      def map_tool(t)
        func = t[:function] || {}
        {
          name:         func[:name],
          description:  func[:description],
          input_schema: func[:parameters] || { type: "object", properties: {} }
        }
      end

      def map_tool_calls(blocks)
        blocks.map do |b|
          {
            "id"       => b["id"],
            "type"     => "function",
            "function" => {
              "name"      => b["name"],
              "arguments" => (b["input"] || {}).to_json
            }
          }
        end
      end
    end
  end
end
