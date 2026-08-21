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
            maxOutputTokens: payload[:max_tokens],
            # Gemini 3+ takes a discrete thinkingLevel, upper-cased, nested under
            # thinkingConfig. (Gemini 2.5 instead takes a numeric thinkingBudget,
            # and the two are mutually exclusive — sending both is a 400.)
            thinkingConfig: thinking_config(payload)
          }.compact
        }
        if payload[:tools]&.any?
          gemini_payload[:tools] = [{ function_declarations: payload[:tools].map { |t| map_tool(t) } }]
        end
        gemini_payload
      end

      def thinking_config(payload)
        return nil if payload[:reasoning_effort].blank?

        { thinkingLevel: payload[:reasoning_effort].to_s.upcase }
      end

      # `:gemini_signed` is the shape this API wants: a `thought` part carrying
      # the `thoughtSignature` Gemini issued with it. Messages with no captured
      # signature send no reasoning rather than an unsigned part Gemini cannot
      # replay.
      def default_reasoning_strategies
        [ :gemini_signed ]
      end

      def apply_reasoning_strategies!(messages, strategies)
        return SolidLoop::Dialects::ReasoningPacker.empty_report unless messages.is_a?(Array)

        strategies = default_reasoning_strategies if strategies.nil?

        # Gemini filter: only keep gemini-specific and universal XML strategies
        filtered = Array(strategies).select { |s| [ :gemini_signed, :xml, :xml! ].include?(s) }

        SolidLoop::Dialects::ReasoningPacker.pack_all(messages, filtered)
      end

      # `thought` on a Part is a BOOLEAN flag, not the text: a thought part is
      # `{ "thought" => true, "text" => "..." }`, and its text lives in the same
      # `text` key an ordinary answer uses. Reading `part["thought"]` as the
      # reasoning yields `true`, and taking the first part with a `text` yields
      # the thought summary as the visible answer — the reasoning and the reply
      # swap places. Thought parts are therefore filtered out before the answer
      # is read, and only their `text` is collected as reasoning.
      def extract_message_data(data)
        candidate = data.dig("candidates", 0) || {}
        content_obj = candidate.dig("content") || {}
        parts = content_obj.dig("parts") || []

        thought_parts, answer_parts = parts.partition { |p| p["thought"] }
        text_part = answer_parts.find { |p| p["text"].present? }
        tool_calls_part = parts.select { |p| p["functionCall"].present? }
        reasoning = thought_parts.filter_map { |p| p["text"].presence }.join

        {
          content: text_part&.dig("text"),
          reasoning: reasoning.presence,
          tool_calls: map_tool_calls_from_gemini(tool_calls_part),
          metadata: { "thought_signature" => extract_thought_signature(parts) }.compact
        }
      end

      # The signature rides on a Part, never on the candidate — usually the
      # thought part, but on a tool-calling turn Gemini attaches it to the
      # `functionCall` part instead.
      def extract_thought_signature(parts)
        parts.each do |part|
          signature = part["thoughtSignature"] ||
                      part["thought_signature"] ||
                      part.dig("functionCall", "thoughtSignature") ||
                      part.dig("functionCall", "thought_signature")
          return signature if signature.present?
        end
        nil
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
        if m[:thought].present?
          # `thought: true` flags the part; the text goes in `text`, exactly as
          # it arrived. The packer only sets :thought together with its
          # signature (see ReasoningPacker).
          parts << { thought: true, text: m[:thought], thoughtSignature: m[:thought_signature] }.compact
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
