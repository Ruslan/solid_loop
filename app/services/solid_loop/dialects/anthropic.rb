# frozen_string_literal: true

module SolidLoop
  module Dialects
    class Anthropic
      # Anthropic REQUIRES max_tokens on every request (unlike the OpenAI
      # dialect, where an absent key lets the provider pick), so this dialect
      # must supply one when the agent did not. 64k matches the recommended
      # default for STREAMING requests, which is what SolidLoop does by default
      # (`Base#streaming?` is true) — a low cap truncates a turn mid-`tool_use`,
      # which costs a whole agent step, not just a sentence. Current Claude
      # models accept up to 128k output tokens; override per agent via
      # `Base#max_tokens` when you want a tighter ceiling.
      DEFAULT_MAX_TOKENS = 64_000

      def completion_url(base_url)
        base_url.to_s.gsub(/\/+$/, "") + "/v1/messages"
      end

      def auth_headers(api_token)
        h = { "anthropic-version" => "2023-06-01" }
        h["x-api-key"] = api_token if api_token.present?
        h
      end

      # Anthropic's native shape is a `thinking` content block carrying the
      # signature the server issued with it. That signature is the whole point:
      # Anthropic verifies it, so a replayed thought is provably the model's own
      # and does not have to be re-billed as ordinary text in the body. Messages
      # with no captured signature (anything written before this dialect started
      # storing one) send no reasoning rather than a block that would 400.
      def default_reasoning_strategies
        [ :anthropic_signed ]
      end

      def apply_reasoning_strategies!(messages, strategies)
        return SolidLoop::Dialects::ReasoningPacker.empty_report unless messages.is_a?(Array)

        strategies = default_reasoning_strategies if strategies.nil?

        filtered = Array(strategies).reject { |s| s == :gemini_signed }
        SolidLoop::Dialects::ReasoningPacker.pack_all(messages, filtered)
      end

      def render_payload(payload)
        messages = payload[:messages] || []

        # Extract system message — Anthropic puts it outside messages array
        system_msg = messages.find { |m| m[:role] == "system" }
        non_system  = messages.reject { |m| m[:role] == "system" }

        anthropic_payload = {
          model:      payload[:model],
          max_tokens: payload[:max_tokens] || DEFAULT_MAX_TOKENS,
          messages:   merge_tool_results(non_system.map { |m| map_message(m) })
        }.compact

        anthropic_payload[:system]      = system_msg[:content] if system_msg
        anthropic_payload[:temperature] = payload[:temperature] if payload[:temperature]

        # Anthropic nests the effort level inside output_config rather than
        # taking a top-level parameter the way OpenAI-compatible endpoints do.
        if payload[:reasoning_effort].present?
          anthropic_payload[:output_config] = { effort: payload[:reasoning_effort].to_s }
        end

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
          tool_calls: map_tool_calls(tool_blocks),
          # Kept under the same metadata key the Gemini dialect uses, so
          # MessageBuilding has one place to read a signature from.
          metadata:   { "thought_signature" => thinking_block&.dig("signature") }.compact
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
          metadata:   res[:metadata].merge({ "model" => data["model"].presence }.compact)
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
          # The thinking block must come first, and must carry its signature —
          # the packer only sets the pair together (see ReasoningPacker).
          if m[:thinking].present?
            content << { type: "thinking", thinking: m[:thinking], signature: m[:thinking_signature] }
          end
          content << { type: "text", text: m[:content] } if m[:content].present?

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
