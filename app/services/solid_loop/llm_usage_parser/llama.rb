module SolidLoop
  class LlmUsageParser
    # llama.cpp's `timings` block. The field names are a trap: `prompt_n` counts
    # only the tokens this request actually had to PROCESS, while `cache_n`
    # counts the ones served from its prompt cache. The full prompt is their sum.
    #
    # Reading `prompt_n` as the prompt (as this did) understates every turn of a
    # long conversation by the whole reused prefix, and the error compounds: in a
    # 30-turn agent loop the recorded prompt fell to a few hundred tokens while
    # the real context was near 37k. The signature is unmistakable in the data —
    # `cache_n` of each turn equals the previous turn's true total, and 127 of
    # 169 recorded turns had `cache_n > prompt_n`, which is impossible if
    # `prompt_n` were the whole prompt.
    class Llama
      def self.call(timings)
        fresh  = timings["prompt_n"].to_i
        cached = timings["cache_n"].to_i
        prompt = fresh + cached

        {
          tokens_prompt: prompt,
          tokens_completion: timings["predicted_n"].to_i,
          tokens_total: prompt + timings["predicted_n"].to_i,
          tokens_prompt_cached: cached,
          tps: timings["predicted_per_second"].to_f.round(2)
        }
      end
    end
  end
end
