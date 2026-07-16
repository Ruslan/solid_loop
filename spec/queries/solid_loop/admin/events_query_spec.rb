require "rails_helper"

RSpec.describe SolidLoop::Admin::EventsQuery, type: :model do
  def result_for(params)
    described_class.new(params).call
  end

  describe "#call" do
    it "returns all events ordered by created_at desc by default" do
      old = create(:solid_loop_event, created_at: 2.days.ago)
      new = create(:solid_loop_event, created_at: 1.hour.ago)

      expect(result_for({})).to eq([ new, old ])
    end

    it "filters by loop_id" do
      loop_record = create(:solid_loop_loop)
      wanted = create(:solid_loop_event, loop: loop_record)
      create(:solid_loop_event)

      expect(result_for({ loop_id: loop_record.id.to_s })).to eq([ wanted ])
    end

    it "filters by name" do
      wanted = create(:solid_loop_event, name: "mcp_tool_call")
      create(:solid_loop_event, name: "llm_completion")

      expect(result_for({ name: "mcp_tool_call" })).to eq([ wanted ])
    end

    it "filters by eventable_type" do
      wanted = create(:solid_loop_event, eventable: create(:solid_loop_loop))
      create(:solid_loop_event, eventable: create(:solid_loop_message))

      expect(result_for({ eventable_type: "SolidLoop::Loop" })).to eq([ wanted ])
    end

    it "ignores blank filters" do
      event = create(:solid_loop_event)

      expect(result_for({ loop_id: "", name: "  ", eventable_type: nil })).to eq([ event ])
    end
  end
end
