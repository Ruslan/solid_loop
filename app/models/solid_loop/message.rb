module SolidLoop
  class Message < ApplicationRecord
    belongs_to :loop, inverse_of: :messages
    has_many :tool_calls, class_name: "SolidLoop::ToolCall", dependent: :destroy, inverse_of: :message
    has_many :events, as: :eventable, class_name: "SolidLoop::Event", dependent: :destroy, inverse_of: :eventable
    enum :status, {
      pending: "pending",
      processing: "processing",
      success: "success",
      failed: "failed"
    }, default: :pending

    enum :role, {
      system: "system",
      user: "user",
      assistant: "assistant",
      tool: "tool"
    }

    # Shortest decode window (seconds) from which a throughput figure is believed.
    # Below it the ratio is dominated by measurement noise: when the whole
    # response arrives in a single chunk, `duration_generation` and `ttft` nearly
    # coincide, the denominator collapses toward zero and the quotient explodes
    # into the thousands. Measured against real traffic, one turn in ~200 lands
    # there and reports ~9200 tok/s; every other turn sits under 80.
    MIN_DECODE_WINDOW = 0.25

    # Tokens per second over the DECODE window only — prefill (ttft) is excluded,
    # so this is generation speed rather than end-to-end latency. Returns 0.0
    # when the window is too short to measure, which callers render as "no data"
    # rather than as a zero throughput.
    def self.derive_tps(tokens_completion:, duration_generation:, ttft:)
      tokens = tokens_completion.to_i
      return 0.0 unless tokens.positive?

      window = duration_generation.to_f - ttft.to_f
      return 0.0 if window < MIN_DECODE_WINDOW

      (tokens / window).round(2)
    end

    # Prefers the PERSISTED column so Ruby and SQL agree: aggregating `tps` in a
    # query and reading `message.tps` must not disagree. Falls back to deriving
    # it for rows written before the column was populated for every provider
    # (only the llama.cpp parser reported a rate; the OpenAI/Anthropic/Gemini
    # parsers stored 0.0, so historical rows on those providers hold nothing).
    def tps
      persisted = self[:tps].to_f
      return persisted if persisted.positive?

      self.class.derive_tps(
        tokens_completion: tokens_completion,
        duration_generation: duration_generation,
        ttft: ttft
      )
    end

    def cumulative_duration
      # Sum of generation durations and tool durations for all messages in the loop up to (and including) this one
      previous_messages = loop.messages.where("created_at <= ?", created_at)

      gen_dur = previous_messages.sum(:duration_generation)

      # Sum tool durations from tool calls associated with these messages
      tool_dur = SolidLoop::ToolCall.where(message_id: previous_messages.map(&:id)).sum(:duration)

      (gen_dur + tool_dur).round(3)
    end

    after_create_commit :broadcast_creation

    def trigger_content_append(new_content, new_reasoning = nil, tool_calls_raw = [], ttft: 0.0, duration_thinking: 0.0, duration_generation: 0.0, tokens_completion: 0)
      update_columns(
        content: new_content,
        reasoning_content: new_reasoning,
        tool_calls_raw: tool_calls_raw,
        ttft: ttft,
        duration_thinking: duration_thinking,
        duration_generation: duration_generation,
        tokens_completion: tokens_completion
      )
      broadcast_update
    end

    def broadcast_update
      ActiveSupport::Notifications.instrument("solid_loop.message_updated", message: self)
    end

    private

    def broadcast_creation
      ActiveSupport::Notifications.instrument("solid_loop.message_created", message: self)
    end
  end
end
