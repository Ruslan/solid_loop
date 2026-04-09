# frozen_string_literal: true

module SolidLoop
  # Value object to hold raw timing and token metrics from the network layer.
  LlmMetrics = Struct.new(
    :ttft,                # Time to First Token
    :duration_thinking,   # Time spent in reasoning/thought
    :duration_generation, # Total time from request start
    :tokens_completion,   # Estimated tokens during stream
    keyword_init: true
  ) do
    def to_h
      super.to_h.compact
    end
  end
end
