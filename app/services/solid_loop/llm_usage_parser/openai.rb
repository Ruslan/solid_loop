# frozen_string_literal: true

module SolidLoop
  class LlmUsageParser
    class Openai
      def self.call(usage)
        {
          tokens_prompt: usage["prompt_tokens"].to_i,
          tokens_completion: usage["completion_tokens"].to_i,
          tokens_total: usage["total_tokens"].to_i,
          tokens_prompt_cached: usage.dig("prompt_tokens_details", "cached_tokens").to_i,
          cost: usage["cost"].to_f, # Directly from provider
          tps: 0.0
        }
      end
    end
  end
end
