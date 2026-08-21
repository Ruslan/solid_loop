require "rails_helper"

# The "tools as typed output" contract (README): a host that knows the work is
# finished may end its own loop in `completed`, without a further LLM request and
# without any gem API beyond `configure_llm_middlewares`.
#
# This pins the recipe the README hands out, which lives verbatim in
# TypedOutputAgent. The claims worth defending are that the host-driven terminal
# is INDISTINGUISHABLE from a model-driven one — same status, same cleared lease,
# no orphaned shell, nothing for the reaper — and that it costs one request fewer.
RSpec.describe "host-driven completion (tools as typed output)", type: :integration do
  let(:llm_url)   { "http://llm.local" }
  let(:api_token) { "test-token" }
  let(:mcp_url)   { "http://mcp.local" }

  let(:llm) { StreamingLlmEmulator.new(llm_url, api_token) }
  let(:mcp) do
    McpEmulator.new(mcp_url, required_headers: { "X-Workspace-Id" => TestAgent::WORKSPACE_ID }, tools: [
      tool("list_files", "Lists files in the working directory"),
      tool("read_file", "Reads a file by path", path: { type: "string" }),
      tool("write_file", "Writes content to file", path: { type: "string" }, content: { type: "string" }),
      tool("shell", "Runs a shell command", command: { type: "string" })
    ])
  end

  before do
    WebMock.disable_net_connect!
    ActiveJob::Base.queue_adapter = :inline
  end

  after { ActiveJob::Base.queue_adapter = :test }

  def start(agent_class)
    agent_class.start!(
      subject: nil, message: "Do the task", streaming: false,
      base_url: llm_url, api_token: api_token, model: "test-model"
    ).reload
  end

  def answer_with_one_tool_call
    llm.set_answer(/Do the task/, {
      role: "assistant", content: nil,
      tool_calls: [ { "id" => "c1", "type" => "function",
                      "function" => { "name" => "list_files", "arguments" => "{}" } } ]
    })
  end

  describe "when every tool call of the turn succeeded" do
    before do
      llm
      mcp
      mcp.set_tool_result("list_files", "a.txt")
      answer_with_one_tool_call
    end

    it "ends in completed without spending another request" do
      loop_record = start(TypedOutputAgent)

      expect(loop_record.status).to eq("completed")
      expect(llm.requests.size).to eq(1)
    end

    it "leaves no lease, no generation token and nothing for the reaper" do
      loop_record = start(TypedOutputAgent)

      expect(loop_record.execution_token).to be_nil
      expect(loop_record.lease_expires_at).to be_nil
      expect(loop_record.error_message).to be_blank
      expect(SolidLoop.reap!.total).to eq(0)
    end

    # The recipe's placement rule, stated as an assertion: sitting before
    # NetworkCalling means no assistant shell was ever created for the turn that
    # did not happen. A shell stranded in `processing` is what a later insertion
    # point would leave behind.
    it "strands no processing assistant shell" do
      loop_record = start(TypedOutputAgent)

      expect(loop_record.messages.where(status: "processing")).to be_empty
      expect(loop_record.messages.where(role: "assistant").count).to eq(1)
    end

    it "counts only the turn that actually happened" do
      expect(start(TypedOutputAgent).step_count).to eq(1)
    end

    # The point of the whole exercise: `completed` is not swept up by the
    # documented "restart what stalled" idiom, which is what makes it the right
    # terminal and `paused` the wrong one.
    it "is not re-entered by a stalled-loop sweep" do
      loop_record = start(TypedOutputAgent)

      expect(TypedOutputAgent.new(loop_record).resume!(from: %i[paused failed])).to be(false)
      expect(loop_record.reload.status).to eq("completed")
      expect(llm.requests.size).to eq(1)
    end
  end

  describe "compared with a model-driven completion of the same work" do
    # The emulator consumes an answer once it matches, so each run is armed
    # separately rather than sharing a `before`.
    def arm!
      llm.set_answer(/Do the task/, {
        role: "assistant", content: nil,
        tool_calls: [ { "id" => "c1", "type" => "function",
                        "function" => { "name" => "list_files", "arguments" => "{}" } } ]
      })
      llm.set_answer(/a\.txt/, { role: "assistant", content: "done" })
    end

    before do
      llm
      mcp
      mcp.set_tool_result("list_files", "a.txt")
    end

    it "reaches the same terminal state one request sooner" do
      arm!
      by_model = start(TestAgent)
      model_requests = llm.requests.size

      arm!
      by_host = start(TypedOutputAgent)
      host_requests = llm.requests.size - model_requests

      expect(by_host.status).to eq(by_model.status)
      expect(by_host.execution_token).to eq(by_model.execution_token)
      expect(by_host.lease_expires_at).to eq(by_model.lease_expires_at)
      expect(by_host.messages.where(status: "processing").count)
        .to eq(by_model.messages.where(status: "processing").count)
      expect(host_requests).to eq(model_requests - 1)
    end
  end

  describe "when a tool call did not succeed" do
    before do
      llm
      mcp
      mcp.set_tool_result("list_files", "a.txt")

      llm.set_answer(/Do the task/, {
        role: "assistant", content: nil,
        tool_calls: [ { "id" => "c0", "type" => "function",
                        "function" => { "name" => "delete_everything", "arguments" => "{}" } } ]
      })
      llm.set_answer(/Available tools:/, {
        role: "assistant", content: nil,
        tool_calls: [ { "id" => "c1", "type" => "function",
                        "function" => { "name" => "list_files", "arguments" => "{}" } } ]
      })
    end

    # The predicate is `all?(&:is_success)` and not "did every call answer",
    # precisely so an unsuccessful call still reaches the model. Keeping error
    # results as ordinary tool responses is the gem's documented behaviour and
    # the recipe must not quietly cut the self-correction short.
    it "does not end the loop, and self-correction still runs to completion" do
      loop_record = start(TypedOutputAgent)

      expect(llm.requests.size).to eq(2)
      expect(loop_record.status).to eq("completed")
      expect(loop_record.messages.where(role: "tool").order(:id).first.content)
        .to include("Tool call rejected: `delete_everything`")
      expect(loop_record.messages.where(role: "tool").order(:id).last.content).to eq("a.txt")
    end
  end

  def tool(name, description, **properties)
    {
      "name" => name,
      "description" => description,
      "inputSchema" => { "type" => "object", "properties" => properties.transform_values(&:stringify_keys) }
    }
  end
end
