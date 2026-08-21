# frozen_string_literal: true

module SolidLoop
  module Dialects
    class OpenAi
      def completion_url(base_url)
        base_url.to_s.gsub(/\/+$/, "") + "/v1/chat/completions"
      end

      def auth_headers(api_token)
        api_token.present? ? { "Authorization" => "Bearer #{api_token}" } : {}
      end

      # The Chat Completions schema has a slot for this — `reasoning_content` on
      # the assistant message, the mirror of the field the server answers with —
      # so use it rather than welding `<think>` into the body. Measured against
      # vLLM's /tokenize on the Qwen3 template, the same six-message
      # conversation costs 1438 prompt tokens welded and 108 in the field; the
      # template drops the field from history, which is what Qwen3's own
      # guidance asks for. Hosts whose provider strips the field can set
      # `reasoning_strategies` back to `[:xml]`.
      def default_reasoning_strategies
        [ "reasoning_content" ]
      end

      def apply_reasoning_strategies!(messages, strategies)
        return SolidLoop::Dialects::ReasoningPacker.empty_report unless messages.is_a?(Array)

        strategies = default_reasoning_strategies if strategies.nil?

        # OpenAI filter: remove Gemini-specific strategies, allow XML and string fields
        filtered = Array(strategies).reject { |s| s == :gemini_signed }

        SolidLoop::Dialects::ReasoningPacker.pack_all(messages, filtered)
      end

      def extract_message_data(data)
        choice = data.dig("choices", 0, "message") || data.dig("choices", 0, "delta") || {}
        {
          content: choice["content"],
          reasoning: choice["reasoning_content"] || choice["reasoning"] || choice["thought"],
          tool_calls: choice["tool_calls"] || []
        }
      end

      def normalize_response(data, fallback_text: "", fallback_messages_text: "")
        choice = data.dig("choices", 0, "message") || data.dig("choices", 0, "delta") || {}

        usage_data =
          if data["usage"].is_a?(Hash) && data["usage"]["total_tokens"].to_i > 0
            SolidLoop::LlmUsageParser::Openai.call(data["usage"])
          elsif data["timings"].is_a?(Hash)
            SolidLoop::LlmUsageParser::Llama.call(data["timings"])
          else
            SolidLoop::LlmUsageParser.estimate(fallback_text, fallback_messages_text)
          end

        reasoning_field =
          if choice["reasoning_content"] then "reasoning_content"
          elsif choice["reasoning"] then "reasoning"
          elsif choice["thought"] then "thought"
          end

        {
          content: choice["content"],
          reasoning: choice[reasoning_field],
          tool_calls: choice["tool_calls"] || [],
          usage: usage_data,
          metadata: { "reasoning_field" => reasoning_field, "model" => data["model"].presence }.compact
        }
      end
    end
  end
end
