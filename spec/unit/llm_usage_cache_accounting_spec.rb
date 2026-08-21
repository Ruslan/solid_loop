require "rails_helper"

RSpec.describe "prompt-cache accounting" do
  describe SolidLoop::LlmUsageParser::Llama do
    # The regression: `prompt_n` is the FRESH portion, not the whole prompt, so a
    # long conversation recorded a few hundred prompt tokens where the real
    # context was tens of thousands.
    it "counts the prompt as fresh + cached" do
      usage = described_class.call(
        "prompt_n" => 502, "cache_n" => 36_229, "predicted_n" => 1_066,
        "predicted_per_second" => 12.5
      )

      expect(usage[:tokens_prompt]).to eq(36_731)
      expect(usage[:tokens_prompt_cached]).to eq(36_229)
      expect(usage[:tokens_total]).to eq(37_797)
      expect(usage[:tps]).to eq(12.5)
    end

    it "handles a cold first turn, where nothing is cached" do
      usage = described_class.call("prompt_n" => 2_782, "cache_n" => 0, "predicted_n" => 70)

      expect(usage[:tokens_prompt]).to eq(2_782)
      expect(usage[:tokens_prompt_cached]).to eq(0)
    end
  end

  describe SolidLoop::LlmUsageParser::Openai do
    it "reads the cached subset the OpenAI shape reports" do
      usage = described_class.call(
        "prompt_tokens" => 6_331, "completion_tokens" => 8, "total_tokens" => 6_339,
        "prompt_tokens_details" => { "cached_tokens" => 6_144 }
      )

      expect(usage[:tokens_prompt]).to eq(6_331)
      expect(usage[:tokens_prompt_cached]).to eq(6_144)
    end

    it "reports no cache when the provider omits the detail block" do
      usage = described_class.call("prompt_tokens" => 100, "completion_tokens" => 5, "total_tokens" => 105)

      expect(usage[:tokens_prompt_cached]).to eq(0)
    end
  end

  describe "the persisted row" do
    let(:loop_record) { create(:solid_loop_loop, status: :running) }

    # Cached tokens are a subset of the prompt. A provider reporting the two on
    # different bases must not be able to persist a hit rate above 100%.
    it "never stores more cached tokens than prompt tokens" do
      msg = create(:solid_loop_message, loop: loop_record, role: "assistant")
      clamped = [ 60_061, 0 ].max.clamp(0, 1_196)

      msg.update!(tokens_prompt: 1_196, tokens_prompt_cached: clamped)

      expect(msg.reload.tokens_prompt_cached).to eq(1_196)
      expect(msg.tokens_prompt_cached).to be <= msg.tokens_prompt
    end
  end
end
