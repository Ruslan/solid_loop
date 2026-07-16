require "rails_helper"

RSpec.describe SolidLoop::ToolMiddlewares::ToolExecution do
  # The canonical `executed_at` write is fenced with BOTH tokens:
  # a running loop on THIS generation + a live per-tool lease held by this
  # worker. Wire both so the middleware writes canonically in isolation.
  let(:execution_token) { SecureRandom.uuid }
  let(:lease_token) { SecureRandom.uuid }
  let(:loop_record) do
    create(:solid_loop_loop, status: "running", execution_token: execution_token, agent_class_name: "TestAgent")
  end
  let(:message) { create(:solid_loop_message, loop: loop_record, role: "assistant") }
  let(:mcp_session) { create(:solid_loop_mcp_session, loop: loop_record) }

  def build_env(tool_call)
    tool_call.update!(lease_token: lease_token, leased_until: 1.hour.from_now) if tool_call.executed_at.nil?
    env = SolidLoop::Pipeline::ToolContext.new(tool_call_id: tool_call.id)
    env.tool_call = tool_call
    env.loop = loop_record
    env.agent = loop_record.agent
    env.execution_token = execution_token
    env.lease_token = lease_token
    env
  end

  describe "unknown tool branch" do
    it "rejects the call, lists the loop's MCP tools and marks it unsuccessful" do
      create(:solid_loop_mcp_tool, mcp_session: mcp_session, name: "list_files")
      create(:solid_loop_mcp_tool, mcp_session: mcp_session, name: "check_task")
      tool_call = create(:solid_loop_tool_call, message: message, function_name: "does_not_exist")

      env = build_env(tool_call)
      described_class.new(->(_e) { }).call(env)

      expect(env.is_success).to be(false)
      expect(env.result).to include("Tool call rejected: `does_not_exist`")
      expect(env.result).to include("- check_task")
      expect(env.result).to include("- list_files")
      expect(tool_call.reload.is_success).to be(false)
      expect(tool_call.result).to include("does_not_exist")
      expect(tool_call.executed_at).to be_present
    end

    it "shows '- none' when the loop has no MCP tools" do
      tool_call = create(:solid_loop_tool_call, message: message, function_name: "nope")

      env = build_env(tool_call)
      described_class.new(->(_e) { }).call(env)

      expect(env.result).to include("- none")
    end
  end

  describe "execution checkpoint" do
    it "does not execute an already checkpointed tool call again" do
      create(:solid_loop_mcp_tool, mcp_session: mcp_session, name: "list_files")
      tool_call = create(
        :solid_loop_tool_call,
        message: message,
        function_name: "list_files",
        result: "persisted",
        duration: 1.5,
        is_success: true,
        executed_at: Time.current
      )
      expect(SolidLoop::McpToolExecutionService).not_to receive(:new)

      env = build_env(tool_call)
      described_class.new(->(_e) { }).call(env)

      expect(env.result).to eq("persisted")
      expect(loop_record.reload.duration_tools).to eq(0.0)
    end

    it "honors skip_execution and persists a synthetic result" do
      create(:solid_loop_mcp_tool, mcp_session: mcp_session, name: "list_files")
      tool_call = create(:solid_loop_tool_call, message: message, function_name: "list_files", is_success: nil)
      expect(SolidLoop::McpToolExecutionService).not_to receive(:new)

      env = build_env(tool_call)
      env.skip_execution!(result: "Denied by approver", success: false)
      described_class.new(->(_e) { }).call(env)

      tool_call.reload
      expect(tool_call.result).to eq("Denied by approver")
      expect(tool_call.is_success).to be(false)
      expect(tool_call.executed_at).to be_present
    end

    it "backfills a historical response checkpoint instead of repeating the tool" do
      create(:solid_loop_mcp_tool, mcp_session: mcp_session, name: "list_files")
      tool_call = create(
        :solid_loop_tool_call,
        message: message,
        function_name: "list_files",
        result: nil,
        is_success: nil,
        executed_at: nil
      )
      create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: tool_call.tool_call_id, content: "old result")
      expect(SolidLoop::McpToolExecutionService).not_to receive(:new)

      env = build_env(tool_call)
      described_class.new(->(_e) { }).call(env)

      tool_call.reload
      expect(tool_call.result).to eq("old result")
      expect(tool_call.executed_at).to be_present
    end
  end
end
