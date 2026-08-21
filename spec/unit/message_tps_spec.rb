require "rails_helper"

RSpec.describe SolidLoop::Message, "throughput" do
  describe ".derive_tps" do
    it "measures the decode window, excluding prefill" do
      # 600 tokens over a 10s decode window that followed 2s of prefill.
      expect(described_class.derive_tps(tokens_completion: 600, duration_generation: 12.0, ttft: 2.0))
        .to eq(60.0)
    end

    it "treats a missing ttft as no prefill (the non-streaming path)" do
      expect(described_class.derive_tps(tokens_completion: 100, duration_generation: 4.0, ttft: 0.0))
        .to eq(25.0)
    end

    # The regression this guards: when a whole response arrives in one chunk,
    # duration_generation and ttft nearly coincide, and the naive quotient
    # reported thousands of tokens per second.
    it "returns 0.0 rather than an exploded figure when the window collapses" do
      expect(described_class.derive_tps(tokens_completion: 450, duration_generation: 3.0, ttft: 3.0)).to eq(0.0)
      expect(described_class.derive_tps(tokens_completion: 450, duration_generation: 3.0, ttft: 2.9)).to eq(0.0)
    end

    it "returns 0.0 when nothing was generated" do
      expect(described_class.derive_tps(tokens_completion: 0, duration_generation: 5.0, ttft: 0.1)).to eq(0.0)
    end
  end

  describe "#tps" do
    let(:loop_record) { create(:solid_loop_loop) }

    it "returns the persisted column so Ruby and SQL cannot disagree" do
      msg = create(:solid_loop_message, loop: loop_record, role: "assistant",
                                        tokens_completion: 100, duration_generation: 10.0, ttft: 0.0)
      msg.update_columns(tps: 42.5)

      expect(msg.reload.tps).to eq(42.5)
      expect(described_class.where(id: msg.id).average(:tps).to_f).to eq(42.5)
    end

    it "derives a figure for legacy rows whose column was never populated" do
      msg = create(:solid_loop_message, loop: loop_record, role: "assistant",
                                        tokens_completion: 200, duration_generation: 5.0, ttft: 1.0)
      msg.update_columns(tps: 0.0)

      expect(msg.reload.tps).to eq(50.0)
    end

    it "does not explode on a legacy row with a collapsed window" do
      msg = create(:solid_loop_message, loop: loop_record, role: "assistant",
                                        tokens_completion: 900, duration_generation: 2.0, ttft: 2.0)
      msg.update_columns(tps: 0.0)

      expect(msg.reload.tps).to eq(0.0)
    end
  end
end
