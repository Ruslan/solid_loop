module SolidLoop
  class LlmUsageParser
    class Llama
      def self.call(timings)
        {
          tokens_prompt: timings["prompt_n"].to_i,
          tokens_completion: timings["predicted_n"].to_i,
          tokens_total: timings["prompt_n"].to_i + timings["predicted_n"].to_i,
          tokens_prompt_cached: timings["cache_n"].to_i,
          tps: timings["predicted_per_second"].to_f.round(2)
        }
      end
    end
  end
end
