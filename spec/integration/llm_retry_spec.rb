require "rails_helper"

# Transient provider failures (429/5xx) used to kill the whole loop on the first
# occurrence — including a 429 that carried the provider's own `Retry-After`.
RSpec.describe "transient LLM failures", type: :integration do
  let(:llm_url)   { ENV.fetch("TEST_LLM_URL", "http://llm.local") }
  let(:api_token) { ENV.fetch("TEST_API_TOKEN", "test-token") }
  let(:mcp_url)   { ENV.fetch("TEST_MCP_URL", "http://mcp.local") }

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
    allow(SolidLoop.config).to receive(:llm_retry_base_delay).and_return(0.01)
  end

  after { ActiveJob::Base.queue_adapter = :test }

  it "retries a 429 and completes on the next attempt" do
    llm
    mcp
    llm.set_error_response(429, { error: "rate limited" })
    llm.set_answer(/Do the task/, { role: "assistant", content: "Done." })

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload

    expect(loop_record.status).to eq("completed")
    expect(llm.requests.size).to eq(2)
    expect(loop_record.error_message).to be_blank
    expect(loop_record.messages.where(role: "assistant", is_hidden: false).last.content).to eq("Done.")
  end

  it "does not retry a deterministic 4xx" do
    llm
    mcp
    llm.set_error_response(403, { error: "forbidden" }, times: 5)

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload

    expect(loop_record.status).to eq("failed")
    expect(llm.requests.size).to eq(1)
  end

  it "honors llm_retries = 0" do
    llm
    mcp
    allow(SolidLoop.config).to receive(:llm_retries).and_return(0)
    llm.set_error_response(503, { error: "unavailable" }, times: 5)

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload

    expect(loop_record.status).to eq("failed")
    expect(llm.requests.size).to eq(1)
  end

  def tool(name, description, **properties)
    {
      "name" => name,
      "description" => description,
      "inputSchema" => { "type" => "object", "properties" => properties.transform_values(&:stringify_keys) }
    }
  end
end
