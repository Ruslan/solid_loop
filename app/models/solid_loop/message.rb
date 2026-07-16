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

    def tps
      return 0.0 unless tokens_completion.to_i > 0

      # Generation time starts from first token until the end
      # total_duration is duration_generation
      actual_gen_time = duration_generation.to_f - ttft.to_f

      return 0.0 if actual_gen_time <= 0

      (tokens_completion.to_f / actual_gen_time).round(2)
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
