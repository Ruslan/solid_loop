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

    it "suppresses the :xml fallback when a native strategy actually fires" do
      msg = { content: "answer", _sl_reasoning: "because", _sl_signature: "sig" }
      described_class.pack(msg, [:xml, :gemini_signed])
      expect(msg[:content]).to eq("answer")
      expect(msg[:thought]).to eq("because")
    end

    it "falls through to :xml when the native strategy has no signature to fire with" do
      msg = { content: "answer", _sl_reasoning: "because" }
      described_class.pack(msg, [:xml, :gemini_signed])
      expect(msg[:content]).to eq("<think>\nbecause\n</think>\nanswer")
      expect(msg).not_to have_key(:thought)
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

    it "sends nothing at all for :gemini_signed when the signature is blank" do
      msg = { content: "answer", _sl_reasoning: "r" }
      report = described_class.pack(msg, [:gemini_signed])

      expect(msg).to eq(content: "answer")
      expect(report).to eq(chars: 0, inline_chars: 0)
    end

    it "sets thinking and its signature for :anthropic_signed" do
      msg = { content: "answer", _sl_reasoning: "r", _sl_signature: "sig-1" }
      described_class.pack(msg, [:anthropic_signed])
      expect(msg[:thinking]).to eq("r")
      expect(msg[:thinking_signature]).to eq("sig-1")
    end

    it "sends nothing at all for :anthropic_signed when the signature is blank" do
      msg = { content: "answer", _sl_reasoning: "r" }
      described_class.pack(msg, [:anthropic_signed])
      expect(msg).to eq(content: "answer")
    end

    it "forces xml alongside a signed strategy for :xml!" do
      msg = { content: "answer", _sl_reasoning: "r", _sl_signature: "sig-1" }
      described_class.pack(msg, [:xml!, :anthropic_signed])
      expect(msg[:content]).to eq("<think>\nr\n</think>\nanswer")
      expect(msg[:thinking]).to eq("r")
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

  describe ".pack_all" do
    def assistant(reasoning, content: "answer")
      { role: "assistant", content: content, _sl_reasoning: reasoning }
    end

    it "reports nothing carried when no message has reasoning" do
      report = described_class.pack_all([{ role: "user", content: "hi" }], [ :xml ])
      expect(report).to eq(chars: 0, inline_chars: 0, messages: 0)
    end

    it "counts every message it packed and the characters it welded into content" do
      messages = [ assistant("aaaa"), { role: "user", content: "next" }, assistant("bbbbbb") ]
      report = described_class.pack_all(messages, [ :xml ])
      expect(report).to eq(chars: 10, inline_chars: 10, messages: 2)
    end

    it "separates what is carried from what is billed inline" do
      report = described_class.pack_all([ assistant("aaaa") ], [ "reasoning_content" ])
      expect(report).to eq(chars: 4, inline_chars: 0, messages: 1)
    end

    it "leaves the internal keys off the wire" do
      messages = [ assistant("r") ]
      described_class.pack_all(messages, [ "reasoning_content" ])
      expect(messages.first.keys).to contain_exactly(:role, :content, :reasoning_content)
    end
  end
end
