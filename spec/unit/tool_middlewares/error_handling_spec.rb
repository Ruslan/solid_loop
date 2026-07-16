require "rails_helper"

RSpec.describe SolidLoop::ToolMiddlewares::ErrorHandling do
  # A graceful tool error (McpError) is terminalized IN-LINE by the middleware
  # and swallowed (not re-raised) so ActiveJob does not retry a durable failure.
  # A non-graceful error (a bug, a renamed method) is RE-RAISED to the job-level
  # reconciliation wrapper (findings 4/9), which fails the loop under the fence.
  it "terminalizes a graceful error and clears the tool lease under the fence" do
    token = SecureRandom.uuid
    lease = SecureRandom.uuid
    loop_record = create(:solid_loop_loop, status: "running", execution_token: token)
    message = create(:solid_loop_message, loop: loop_record, role: "assistant")
    tool_call = create(:solid_loop_tool_call, message: message, lease_token: lease, leased_until: 1.hour.from_now)
    env = SolidLoop::Pipeline::ToolContext.new(tool_call_id: tool_call.id)
    env.loop = loop_record
    env.tool_call = tool_call
    env.execution_token = token
    env.lease_token = lease
    middleware = described_class.new(->(_env) { raise SolidLoop::McpError, "mcp boom" })

    expect { middleware.call(env) }.not_to raise_error

    expect(loop_record.reload.status).to eq("failed")
    tool_call.reload
    expect(tool_call.error_message).to include("mcp boom")
    expect(tool_call.lease_token).to be_nil
    expect(tool_call.leased_until).to be_nil
  end

  it "re-raises a non-graceful error to the job wrapper without failing the loop itself" do
    token = SecureRandom.uuid
    loop_record = create(:solid_loop_loop, status: "running", execution_token: token)
    message = create(:solid_loop_message, loop: loop_record, role: "assistant")
    tool_call = create(:solid_loop_tool_call, message: message)
    env = SolidLoop::Pipeline::ToolContext.new(tool_call_id: tool_call.id)
    env.loop = loop_record
    env.tool_call = tool_call
    env.execution_token = token
    middleware = described_class.new(->(_env) { raise "boom" })

    expect { middleware.call(env) }.to raise_error(RuntimeError, "boom")

    # The middleware does NOT terminalize non-graceful errors — that is the job
    # wrapper's responsibility (fenced by both tokens).
    expect(loop_record.reload.status).to eq("running")
    expect(tool_call.reload.error_message).to be_nil
  end

  it "does not terminalize a graceful error for a stale generation token" do
    lease = SecureRandom.uuid
    loop_record = create(:solid_loop_loop, status: "running", execution_token: "new-token")
    message = create(:solid_loop_message, loop: loop_record, role: "assistant")
    tool_call = create(:solid_loop_tool_call, message: message, is_success: nil,
                                              lease_token: lease, leased_until: 1.hour.from_now)
    env = SolidLoop::Pipeline::ToolContext.new(tool_call_id: tool_call.id)
    env.loop = loop_record
    env.tool_call = tool_call
    env.execution_token = "old-token"
    env.lease_token = lease
    middleware = described_class.new(->(_env) { raise SolidLoop::McpError, "mcp boom" })

    expect { middleware.call(env) }.not_to raise_error

    expect(loop_record.reload.status).to eq("running")
    tool_call.reload
    expect(tool_call.error_message).to be_nil
    expect(tool_call.is_success).to be_nil
    expect(tool_call.lease_token).to eq(lease)
  end
end
