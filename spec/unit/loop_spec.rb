require "rails_helper"

RSpec.describe SolidLoop::Loop, type: :unit do
  let(:loop_record) { create(:solid_loop_loop) }

  describe "#unresolved_tool_calls" do
    it "returns the unresolved suffix of a tail assistant tool turn in model order" do
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      first = create(:solid_loop_tool_call, message: assistant)
      second = create(:solid_loop_tool_call, message: assistant)
      third = create(:solid_loop_tool_call, message: assistant)
      create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: first.tool_call_id)

      expect(loop_record.unresolved_tool_calls.map(&:id)).to eq([ second.id, third.id ])
    end

    it "ignores an obsolete tool turn when a later user message is the tail" do
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      create(:solid_loop_tool_call, message: assistant)
      create(:solid_loop_message, loop: loop_record, role: "user", content: "new direction")

      expect(loop_record.unresolved_tool_calls).to be_empty
    end

    it "ignores an obsolete tool turn when a later assistant message is the tail" do
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      create(:solid_loop_tool_call, message: assistant)
      create(:solid_loop_message, loop: loop_record, role: "assistant", content: "final answer")

      expect(loop_record.unresolved_tool_calls).to be_empty
    end

    it "returns none when the tail assistant turn has no tool calls" do
      create(:solid_loop_message, loop: loop_record, role: "assistant", content: "plain answer")

      expect(loop_record.unresolved_tool_calls).to be_empty
    end

    it "does not treat trailing tool responses as a turn boundary" do
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      first = create(:solid_loop_tool_call, message: assistant)
      second = create(:solid_loop_tool_call, message: assistant)
      create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: first.tool_call_id)

      expect(loop_record.unresolved_tool_calls.map(&:id)).to eq([ second.id ])
    end

    it "skips hidden messages when locating the tail" do
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      pending = create(:solid_loop_tool_call, message: assistant)
      create(:solid_loop_message, loop: loop_record, role: "user", content: "compaction note", is_hidden: true)

      expect(loop_record.unresolved_tool_calls.map(&:id)).to eq([ pending.id ])
    end
  end
end
