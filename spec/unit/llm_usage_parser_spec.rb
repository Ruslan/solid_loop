require "rails_helper"

RSpec.describe SolidLoop::LlmUsageParser do
  describe ".estimate" do
    it "approximates token counts at four characters per token" do
      result = described_class.estimate("a" * 8, "b" * 40)
      expect(result[:tokens_completion]).to eq(2)
      expect(result[:tokens_prompt]).to eq(10)
      expect(result[:tokens_total]).to eq(12)
      expect(result[:tokens_prompt_cached]).to eq(0)
      expect(result[:cost]).to eq(0.0)
      expect(result[:tps]).to eq(0.0)
    end

    it "treats nil inputs as empty strings" do
      result = described_class.estimate(nil, nil)
      expect(result[:tokens_total]).to eq(0)
    end
  end

  describe SolidLoop::LlmUsageParser::Anthropic do
    it "maps anthropic input/output/cache tokens" do
      result = described_class.call(
        "input_tokens" => 100,
        "output_tokens" => 40,
        "cache_read_input_tokens" => 25
      )
      expect(result[:tokens_prompt]).to eq(100)
      expect(result[:tokens_completion]).to eq(40)
      expect(result[:tokens_total]).to eq(140)
      expect(result[:tokens_prompt_cached]).to eq(25)
    end

    it "defaults missing values to zero" do
      result = described_class.call({})
      expect(result[:tokens_total]).to eq(0)
      expect(result[:tokens_prompt_cached]).to eq(0)
    end
  end

  describe SolidLoop::LlmUsageParser::Openai do
    it "maps openai token counts including cached details" do
      result = described_class.call(
        "prompt_tokens" => 10,
        "completion_tokens" => 5,
        "total_tokens" => 15,
        "prompt_tokens_details" => { "cached_tokens" => 4 },
        "cost" => 0.02
      )
      expect(result[:tokens_prompt]).to eq(10)
      expect(result[:tokens_completion]).to eq(5)
      expect(result[:tokens_total]).to eq(15)
      expect(result[:tokens_prompt_cached]).to eq(4)
      expect(result[:cost]).to eq(0.02)
    end
  end

  describe SolidLoop::LlmUsageParser::Llama do
    it "maps llama.cpp timings into token counts and tps" do
      result = described_class.call(
        "prompt_n" => 12,
        "predicted_n" => 8,
        "cache_n" => 3,
        "predicted_per_second" => 42.456
      )
      # prompt_n is the FRESH portion only; the prompt is prompt_n + cache_n.
      # This expectation previously read 12/20 and so encoded the undercount.
      expect(result[:tokens_prompt]).to eq(15)
      expect(result[:tokens_completion]).to eq(8)
      expect(result[:tokens_total]).to eq(23)
      expect(result[:tokens_prompt_cached]).to eq(3)
      expect(result[:tps]).to eq(42.46)
    end
  end

  describe SolidLoop::LlmUsageParser::Gemini do
    it "maps gemini token counts" do
      result = described_class.call(
        "promptTokenCount" => 7,
        "candidatesTokenCount" => 3,
        "totalTokenCount" => 10
      )
      expect(result[:tokens_prompt]).to eq(7)
      expect(result[:tokens_completion]).to eq(3)
      expect(result[:tokens_total]).to eq(10)
    end
  end
end
