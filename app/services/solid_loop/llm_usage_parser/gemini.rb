# frozen_string_literal: true

module SolidLoop
  class LlmUsageParser
    class Gemini
      def self.call(usage)
        {
          tokens_prompt: usage["promptTokenCount"].to_i,
          tokens_completion: usage["candidatesTokenCount"].to_i,
          tokens_total: usage["totalTokenCount"].to_i,
          tokens_prompt_cached: 0,
          cost: usage["cost"].to_f, # Support if they add it
          tps: 0.0
        }
      end
    end
  end
end
