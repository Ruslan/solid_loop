require "rails_helper"

RSpec.describe "Legacy XML tool call parsing", type: :integration do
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

    llm
    mcp

    mcp.set_tool_result("list_files", "input.txt")

    llm.set_answer(/Do the task/, {
      role: "assistant",
      content: <<~TEXT.strip
        I need to inspect the workspace first.
        <tool_call>{"name":"list_files","arguments":{}}</tool_call>
      TEXT
    })

    llm.set_answer(/input\.txt/, {
      role: "assistant",
      content: "I found the file and completed the task."
    })
  end

  after do
    ActiveJob::Base.queue_adapter = :test
  end

  it "extracts tool calls from legacy XML content and continues the loop" do
    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: true, legacy_xml_tools: true)
    loop_record.reload

    expect(loop_record.status).to eq("completed")
    expect(loop_record.error_message).to be_nil

    assistant_messages = loop_record.messages.where(role: "assistant").order(:id).to_a
    first_assistant = assistant_messages.first
    final_assistant = assistant_messages.last

    expect(first_assistant.tool_calls.count).to eq(1)
    expect(first_assistant.tool_calls.first.function_name).to eq("list_files")
    expect(first_assistant.tool_calls_raw).to include(
      include(
        "type" => "function",
        "function" => include("name" => "list_files", "arguments" => "{}")
      )
    )

    tool_message = loop_record.messages.where(role: "tool").order(:id).last
    expect(tool_message.content).to eq("input.txt")
    expect(final_assistant.content).to eq("I found the file and completed the task.")

    tool_calls = mcp.requests.select { |request| request["method"] == "tools/call" }
    expect(tool_calls.map { |request| request.dig("params", "name") }).to eq([ "list_files" ])
  end

  private

  def tool(name, description, **properties)
    {
      "name" => name,
      "description" => description,
      "inputSchema" => { "type" => "object", "properties" => properties.transform_values(&:stringify_keys) }
    }
  end
end
