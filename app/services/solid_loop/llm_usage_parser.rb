# frozen_string_literal: true

module SolidLoop
  class LlmUsageParser
    def self.estimate(text, messages_text)
      tokens_completion = text.to_s.length / 4
      tokens_prompt = messages_text.to_s.length / 4

      {
        tokens_prompt: tokens_prompt,
        tokens_completion: tokens_completion,
        tokens_total: tokens_prompt + tokens_completion,
        tokens_prompt_cached: 0,
        cost: 0.0,
        tps: 0.0
      }
    end
  end
end
