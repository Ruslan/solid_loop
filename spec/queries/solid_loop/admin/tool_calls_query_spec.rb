require "rails_helper"

RSpec.describe SolidLoop::Admin::ToolCallsQuery, type: :model do
  def result_for(params)
    described_class.new(params).call
  end

  describe "#call" do
    it "returns all tool calls ordered by created_at desc by default" do
      old = create(:solid_loop_tool_call, created_at: 2.days.ago)
      new = create(:solid_loop_tool_call, created_at: 1.hour.ago)

      expect(result_for({})).to eq([ new, old ])
    end

    it "filters by loop_id through the associated message" do
      loop_record = create(:solid_loop_loop)
      message = create(:solid_loop_message, loop: loop_record)
      wanted = create(:solid_loop_tool_call, message: message)
      create(:solid_loop_tool_call)

      expect(result_for({ loop_id: loop_record.id.to_s })).to eq([ wanted ])
    end

    it "filters by function_name" do
      wanted = create(:solid_loop_tool_call, function_name: "read_file")
      create(:solid_loop_tool_call, function_name: "write_file")

      expect(result_for({ function_name: "read_file" })).to eq([ wanted ])
    end

    it "filters successful calls for success values 1/true/success" do
      ok  = create(:solid_loop_tool_call, is_success: true)
      create(:solid_loop_tool_call, is_success: false)

      %w[1 true success].each do |value|
        expect(result_for({ success: value })).to eq([ ok ])
      end
    end

    it "filters failed calls for success values 0/false/failed" do
      create(:solid_loop_tool_call, is_success: true)
      failed = create(:solid_loop_tool_call, is_success: false)

      %w[0 false failed].each do |value|
        expect(result_for({ success: value })).to eq([ failed ])
      end
    end

    it "does not apply the success filter for an unrecognized value" do
      a = create(:solid_loop_tool_call, is_success: true)
      b = create(:solid_loop_tool_call, is_success: false)

      expect(result_for({ success: "maybe" })).to match_array([ a, b ])
    end

    it "does not apply the success filter when the param is blank" do
      a = create(:solid_loop_tool_call, is_success: true)
      b = create(:solid_loop_tool_call, is_success: false)

      expect(result_for({ success: "" })).to match_array([ a, b ])
    end
  end
end
