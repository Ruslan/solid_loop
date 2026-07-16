require "rails_helper"

RSpec.describe SolidLoop::Admin::LoopsQuery, type: :model do
  def result_for(params)
    described_class.new(params).call
  end

  describe "#call" do
    it "returns all loops ordered by created_at desc by default" do
      old = create(:solid_loop_loop, created_at: 2.days.ago)
      new = create(:solid_loop_loop, created_at: 1.hour.ago)

      expect(result_for({})).to eq([ new, old ])
    end

    it "ignores blank string filters" do
      loop_record = create(:solid_loop_loop)

      expect(result_for({ loop_id: "  ", status: "", agent_class_name: nil }))
        .to eq([ loop_record ])
    end

    it "filters by loop_id" do
      wanted = create(:solid_loop_loop)
      create(:solid_loop_loop)

      expect(result_for({ loop_id: wanted.id.to_s })).to eq([ wanted ])
    end

    it "strips a leading # from loop_id" do
      wanted = create(:solid_loop_loop)
      create(:solid_loop_loop)

      expect(result_for({ loop_id: "##{wanted.id}" })).to eq([ wanted ])
    end

    it "filters by a valid status" do
      failed = create(:solid_loop_loop, status: "failed")
      create(:solid_loop_loop, status: "completed")

      expect(result_for({ status: "failed" })).to eq([ failed ])
    end

    it "ignores an unknown status value" do
      a = create(:solid_loop_loop, status: "failed")
      b = create(:solid_loop_loop, status: "completed")

      expect(result_for({ status: "bogus" })).to match_array([ a, b ])
    end

    it "filters by agent_class_name" do
      wanted = create(:solid_loop_loop, agent_class_name: "OtherAgent")
      create(:solid_loop_loop, agent_class_name: "TestAgent")

      expect(result_for({ agent_class_name: "OtherAgent" })).to eq([ wanted ])
    end
  end

  describe "#exact_match" do
    it "returns nil when no loop_id is given" do
      expect(described_class.new({}).exact_match).to be_nil
    end

    it "returns the loop for an existing id" do
      loop_record = create(:solid_loop_loop)

      expect(described_class.new({ loop_id: loop_record.id.to_s }).exact_match)
        .to eq(loop_record)
    end

    it "returns the loop for an id prefixed with #" do
      loop_record = create(:solid_loop_loop)

      expect(described_class.new({ loop_id: "##{loop_record.id}" }).exact_match)
        .to eq(loop_record)
    end

    it "returns nil for a non-existent id" do
      expect(described_class.new({ loop_id: "999999" }).exact_match).to be_nil
    end
  end
end
