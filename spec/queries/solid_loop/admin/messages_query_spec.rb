require "rails_helper"

RSpec.describe SolidLoop::Admin::MessagesQuery, type: :model do
  def result_for(params)
    described_class.new(params).call
  end

  describe "#call" do
    it "returns all messages ordered by created_at desc by default" do
      old = create(:solid_loop_message, created_at: 2.days.ago)
      new = create(:solid_loop_message, created_at: 1.hour.ago)

      expect(result_for({})).to eq([ new, old ])
    end

    it "filters by loop_id" do
      wanted = create(:solid_loop_message)
      create(:solid_loop_message)

      expect(result_for({ loop_id: wanted.loop_id.to_s })).to eq([ wanted ])
    end

    it "filters by a valid role" do
      assistant = create(:solid_loop_message, role: "assistant")
      create(:solid_loop_message, role: "user")

      expect(result_for({ role: "assistant" })).to eq([ assistant ])
    end

    it "ignores an unknown role value" do
      a = create(:solid_loop_message, role: "assistant")
      b = create(:solid_loop_message, role: "user")

      expect(result_for({ role: "nope" })).to match_array([ a, b ])
    end

    it "filters messages that have a tool_call when has_tool_call=1" do
      with_tc    = create(:solid_loop_message, tool_call_id: "abc")
      create(:solid_loop_message, tool_call_id: nil)

      expect(result_for({ has_tool_call: "1" })).to eq([ with_tc ])
    end

    it "does not apply the tool_call filter for other has_tool_call values" do
      a = create(:solid_loop_message, tool_call_id: "abc")
      b = create(:solid_loop_message, tool_call_id: nil)

      expect(result_for({ has_tool_call: "0" })).to match_array([ a, b ])
    end

    it "filters messages that have reasoning_content when has_reasoning=1" do
      with_reasoning = create(:solid_loop_message, reasoning_content: "thinking")
      create(:solid_loop_message, reasoning_content: nil)
      create(:solid_loop_message, reasoning_content: "")

      expect(result_for({ has_reasoning: "1" })).to eq([ with_reasoning ])
    end

    it "combines multiple filters" do
      loop_record = create(:solid_loop_loop)
      wanted = create(:solid_loop_message, loop: loop_record, role: "assistant", tool_call_id: "x")
      create(:solid_loop_message, loop: loop_record, role: "user", tool_call_id: "y")
      create(:solid_loop_message, role: "assistant", tool_call_id: "z")

      expect(result_for({ loop_id: loop_record.id.to_s, role: "assistant", has_tool_call: "1" }))
        .to eq([ wanted ])
    end
  end
end
