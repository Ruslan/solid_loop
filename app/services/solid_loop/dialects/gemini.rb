# frozen_string_literal: true

module SolidLoop
  module Dialects
    class Gemini
      def completion_url(base_url)
        base_url.to_s.gsub(/\/+$/, "") + "/v1beta/models"
      end

      def auth_headers(_api_token)
        {}  # Gemini uses ?key= query param, not a header
      end

      def render_payload(payload)
        gemini_payload = {
          contents: payload[:messages].map { |m| map_message(m) },
          generationConfig: {
            temperature: payload[:temperature],
            maxOutputTokens: payload[:max_tokens]
          }.compact
        }
        if payload[:tools]&.any?
          gemini_payload[:tools] = [{ function_declarations: payload[:tools].map { |t| map_tool(t) } }]
        end
        gemini_payload
      end

      def apply_reasoning_strategies!(messages, strategies)
        return unless messages.is_a?(Array)

        # Gemini filter: only keep gemini-specific and universal XML strategies
        filtered = strategies.select { |s| [:gemini_signed, :xml, :xml!].include?(s) }

        messages.each do |msg|
          SolidLoop::Dialects::ReasoningPacker.pack(msg, filtered)
        end
      end

      def extract_message_data(data)
        candidate = data.dig("candidates", 0) || {}
        content_obj = candidate.dig("content") || {}
        parts = content_obj.dig("parts") || []

        text_part = parts.find { |p| p["text"].present? }
        thought_part = parts.find { |p| p["thought"].present? }
        tool_calls_part = parts.select { |p| p["functionCall"].present? }

        {
          content: text_part&.dig("text"),
          reasoning: thought_part&.dig("thought"),
          tool_calls: map_tool_calls_from_gemini(tool_calls_part),
          metadata: { thought_signature: candidate.dig("thoughtSignature") }.compact
        }
      end

      def normalize_response(data, fallback_text: "", fallback_messages_text: "")
        res = extract_message_data(data)

        usage_data =
          if data["usageMetadata"].is_a?(Hash)
            SolidLoop::LlmUsageParser::Gemini.call(data["usageMetadata"])
          else
            SolidLoop::LlmUsageParser.estimate(fallback_text, fallback_messages_text)
          end

        {
          content: res[:content],
          reasoning: res[:reasoning],
          tool_calls: res[:tool_calls],
          usage: usage_data,
          metadata: res[:metadata].merge({ "model" => data["modelVersion"].presence }.compact)
        }
      end

      private

      def map_message(m)
        role = (m[:role] == "assistant") ? "model" : m[:role]

        if m[:role] == "tool"
          parts = [{ functionResponse: { name: m[:name], response: { content: m[:content] } } }]
          return { role: "user", parts: parts }
        end

        parts = []
        thought = m[:thought] || m[:_sl_reasoning]
        if thought.present?
          thought_part = { thought: thought }
          thought_part[:thoughtSignature] = m[:thought_signature] if m[:thought_signature].present?
          parts << thought_part
        end
        parts << { text: m[:content] } if m[:content].present?

        if m[:tool_calls].present?
          m[:tool_calls].each do |tc|
            args = tc.dig(:function, :arguments)
            args = args.is_a?(String) ? JSON.parse(args) : args rescue args
            parts << { functionCall: { name: tc.dig(:function, :name), args: args } }
          end
        end

        { role: role, parts: parts }
      end

      def map_tool(t)
        func = t.dig(:function) || {}
        { name: func[:name], description: func[:description], parameters: func[:parameters] }
      end

      def map_tool_calls_from_gemini(parts)
        parts.map do |p|
          fc = p["functionCall"]
          {
            "id" => SecureRandom.hex(4),
            "type" => "function",
            "function" => { "name" => fc["name"], "arguments" => fc["args"].to_json }
          }
        end
      end
    end
  end
end
