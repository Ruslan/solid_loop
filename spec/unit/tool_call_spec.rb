require "rails_helper"

RSpec.describe SolidLoop::ToolCall do
  # A tool_call's outcome (result / is_success / executed_at) is written a nested
  # write after its parent assistant message was created. `belongs_to :message,
  # touch: true` bumps the message's updated_at so a host polling messages by
  # `updated_at > cursor` re-syncs the enriched tool_call even once that message
  # is no longer the newest — without it, an outcome (e.g. a rejection) can stay
  # stuck on the client.
  it "touches the parent message when the tool_call outcome fills in" do
    tool_call = create(:solid_loop_tool_call)
    message = tool_call.message

    expect {
      tool_call.update!(is_success: true, result: "the result the model sees")
    }.to change { message.reload.updated_at }
  end
end
