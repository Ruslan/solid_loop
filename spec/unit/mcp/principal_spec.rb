require "rails_helper"

RSpec.describe SolidLoop::Mcp::Principal do
  describe ".wrap" do
    it "uses a bare String as both key and label, preserving it as context" do
      p = described_class.wrap("alice")

      expect(p.key).to eq("alice")
      expect(p.label).to eq("alice")
      expect(p.to_context).to eq("alice")
    end

    it "coerces a Symbol to its string form" do
      p = described_class.wrap(:bob)

      expect(p.key).to eq("bob")
      expect(p.to_context).to eq(:bob) # raw value handed to handlers unchanged
    end

    it "honors an object exposing #key and #label separately" do
      obj = Struct.new(:key, :label).new("user:42", "Alice A.")
      p   = described_class.wrap(obj)

      expect(p.key).to eq("user:42")
      expect(p.label).to eq("Alice A.")
      expect(p.to_context).to be(obj)
    end

    it "derives a STABLE key from a persisted ActiveRecord principal (GlobalID)" do
      record = create(:solid_loop_loop)

      first  = described_class.wrap(record)
      # A different in-memory instance of the SAME record must yield the SAME
      # key — otherwise a caller could never reuse their session across requests.
      second = described_class.wrap(SolidLoop::Loop.find(record.id))

      expect(first.key).to eq(second.key)
      expect(first.key).to include("Loop")
      expect(first.key).not_to include("0x") # not the unstable default #to_s
      expect(first.to_context).to be(record)
    end

    it "returns a Principal unchanged when already wrapped" do
      p = described_class.wrap("alice")
      expect(described_class.wrap(p)).to be(p)
    end
  end
end
