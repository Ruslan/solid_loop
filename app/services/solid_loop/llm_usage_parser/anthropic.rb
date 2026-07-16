# frozen_string_literal: true

module SolidLoop
  class LlmUsageParser
    class Anthropic
      def self.call(usage)
        input  = usage["input_tokens"].to_i
        output = usage["output_tokens"].to_i
        cached = usage.dig("cache_read_input_tokens").to_i

        {
          tokens_prompt:        input,
          tokens_completion:    output,
          tokens_total:         input + output,
          tokens_prompt_cached: cached,
          cost:                 0.0,
          tps:                  0.0
        }
      end
    end
  end
end
