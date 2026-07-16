require "rails_helper"

RSpec.describe SolidLoop::Dialects::ReasoningPacker do
  describe ".pack" do
    it "does nothing and removes reasoning keys when reasoning is blank" do
      msg = { content: "hi", _sl_reasoning: "", _sl_signature: "sig" }
      described_class.pack(msg, [:xml])
      expect(msg).to eq(content: "hi")
    end

    it "wraps content in a <think> block for the :xml strategy" do
      msg = { content: "answer", _sl_reasoning: "because" }
      described_class.pack(msg, [:xml])
      expect(msg[:content]).to eq("<think>\nbecause\n</think>\nanswer")
      expect(msg).not_to have_key(:_sl_reasoning)
    end

    it "suppresses the :xml fallback when a native strategy is present" do
      msg = { content: "answer", _sl_reasoning: "because" }
      described_class.pack(msg, [:xml, :gemini_signed])
      expect(msg[:content]).to eq("answer")
      expect(msg[:thought]).to eq("because")
    end

    it "forces xml wrapping for :xml! even alongside a native strategy" do
      msg = { content: "answer", _sl_reasoning: "because" }
      described_class.pack(msg, [:xml!, :gemini_signed])
      expect(msg[:content]).to eq("<think>\nbecause\n</think>\nanswer")
    end

    it "sets thought and thought_signature for :gemini_signed" do
      msg = { content: "answer", _sl_reasoning: "r", _sl_signature: "sig-1" }
      described_class.pack(msg, [:gemini_signed])
      expect(msg[:thought]).to eq("r")
      expect(msg[:thought_signature]).to eq("sig-1")
    end

    it "omits thought_signature when signature is blank" do
      msg = { content: "answer", _sl_reasoning: "r" }
      described_class.pack(msg, [:gemini_signed])
      expect(msg[:thought]).to eq("r")
      expect(msg).not_to have_key(:thought_signature)
    end

    it "assigns reasoning to an arbitrary string field name" do
      msg = { content: "answer", _sl_reasoning: "r" }
      described_class.pack(msg, ["reasoning_content"])
      expect(msg[:reasoning_content]).to eq("r")
    end
  end

  describe ".apply_xml!" do
    it "prepends a think block to the content" do
      msg = { content: "body" }
      described_class.apply_xml!(msg, "reasoning")
      expect(msg[:content]).to eq("<think>\nreasoning\n</think>\nbody")
    end
  end
end
