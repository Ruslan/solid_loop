require "rails_helper"

RSpec.describe "TestAgent full loop with MCP tools", type: :integration do
  let(:llm_url)   { ENV.fetch("TEST_LLM_URL",  "http://llm.local") }
  let(:api_token) { ENV.fetch("TEST_API_TOKEN", "test-token") }
  let(:mcp_url)   { ENV.fetch("TEST_MCP_URL",   "http://mcp.local") }

  let(:llm) { StreamingLlmEmulator.new(llm_url, api_token) }
  let(:mcp) do
    McpEmulator.new(mcp_url, required_headers: { "X-Workspace-Id" => TestAgent::WORKSPACE_ID }, tools: [
      tool("list_files",  "Lists files in the working directory"),
      tool("read_file",   "Reads a file by path",  path: { type: "string" }),
      tool("write_file",  "Writes content to file", path: { type: "string" }, content: { type: "string" }),
      tool("shell",       "Runs a shell command",   command: { type: "string" })
    ])
  end

  before do
    WebMock.disable_net_connect!
    ActiveJob::Base.queue_adapter = :inline

    # Boot emulators (registers WebMock stubs)
    llm
    mcp

    # Configure MCP tool results for this scenario
    mcp.set_tool_result("list_files",  "input.txt")
    mcp.set_tool_result("write_file",  "File written: main.rb")
    mcp.set_tool_result("shell",       "hello_world")
    mcp.set_tool_result("read_file",   "hello_world")

    # Turn 1: sees input.txt → writes main.rb
    llm.set_answer(/Do the task/, {
      role: "assistant",
      content: "I'll write a Ruby script.",
      tool_calls: [tc("list_files_1", "list_files", {})]
    })

    # Turn 2: sees input.txt → writes main.rb
    llm.set_answer(/input\.txt/, {
      role: "assistant",
      content: "Creating main.rb.",
      tool_calls: [tc("write_file_1", "write_file", { path: "main.rb", content: "puts 'hello_world'" })]
    })

    # Turn 3: file written → runs it
    llm.set_answer(/File written/, {
      role: "assistant",
      content: "Running main.rb.",
      tool_calls: [tc("shell_1", "shell", { command: "ruby main.rb" })]
    })

    # Turn 4: sees output → reads result file
    llm.set_answer(/hello_world/, {
      role: "assistant",
      content: "Script produced output. Reading output.txt.",
      tool_calls: [tc("read_file_1", "read_file", { path: "output.txt" })]
    })

    # Turn 5: final answer (read_file returns hello_world again — matches same pattern)
    llm.set_answer(/hello_world/, {
      role: "assistant",
      content: "Task completed, output.txt created."
    })
  end

  after do
    ActiveJob::Base.queue_adapter = :test
  end

  it "calls an in-process toolset tool (check_task) after remote MCP tool calls complete" do
    llm.clear_answers

    llm.set_answer(/Do the task/, {
      role: "assistant",
      content: "I'll check what files are available.",
      tool_calls: [tc("list_files_2", "list_files", {})]
    })
    llm.set_answer(/input\.txt/, {
      role: "assistant",
      content: "I see input.txt. Writing a Ruby script.",
      tool_calls: [tc("write_file_2", "write_file", { path: "main.rb", content: "puts 'hello_world'" })]
    })
    llm.set_answer(/File written/, {
      role: "assistant",
      content: "Running the script.",
      tool_calls: [tc("shell_2", "shell", { command: "ruby main.rb" })]
    })
    llm.set_answer(/hello_world/, {
      role: "assistant",
      content: "Script ran. Reading output.",
      tool_calls: [tc("read_file_2", "read_file", { path: "output.txt" })]
    })
    # Turn 5: after reading the file, ask the in-process toolset tool to verify
    llm.set_answer(/hello_world/, {
      role: "assistant",
      content: "Output confirmed. Verifying task.",
      tool_calls: [tc("check_task_1", "check_task", { path: "output.txt" })]
    })
    # Turn 6: toolset tool returned — final answer
    llm.set_answer(/Task verified/, {
      role: "assistant",
      content: "Task completed successfully!"
    })

    loop_record = TestAgent.start!(subject: nil, message: "Do the task")
    loop_record.reload

    expect(loop_record.error_message).to be_nil, "Loop failed: #{loop_record.error_message}"
    expect(loop_record.status).to eq("completed")

    tool_messages = loop_record.messages.where(role: "tool").order(:id)
    expect(tool_messages.map(&:content)).to eq([
      "input.txt",
      "File written: main.rb",
      "hello_world",
      "hello_world",
      "Task verified: output.txt is present and correct"
    ])

    final = loop_record.messages.order(:id).last
    expect(final.role).to eq("assistant")
    expect(final.content).to eq("Task completed successfully!")

    # Only 4 remote MCP calls — check_task runs in-process over the local transport
    mcp_tool_calls = mcp.requests.select { |r| r["method"] == "tools/call" }
    expect(mcp_tool_calls.count).to eq(4)

    tasks_session = loop_record.mcp_sessions.find_by!(mcp_name: "tasks")
    expect(tasks_session.transport_kind).to eq("local")
    expect(tasks_session.mcp_tools.pluck(:name)).to match_array(%w[check_task raise_error])

    check_task_call = SolidLoop::ToolCall.find_by!(function_name: "check_task")
    expect(check_task_call.mcp_session_id).to eq(tasks_session.id)
  end

  it "executes the full agent cycle: list → write → shell → read → done" do
    loop_record = TestAgent.start!(subject: nil, message: "Do the task")
    loop_record.reload

    expect(loop_record.error_message).to be_nil, "Loop failed: #{loop_record.error_message}"
    expect(loop_record.status).to eq("completed")

    messages = loop_record.messages.order(:id).to_a

    tool_messages = messages.select { |m| m.role == "tool" }
    expect(tool_messages.map(&:content)).to eq([
      "input.txt",
      "File written: main.rb",
      "hello_world",
      "hello_world"
    ])

    final = messages.last
    expect(final.role).to eq("assistant")
    expect(final.content).to eq("Task completed, output.txt created.")

    # Every assistant turn is stamped with the model that served it (streaming
    # path: shell created in NetworkCalling, stamped in ResponseParsing). The
    # emulator echoes back the requested model, which TestAgent sets to "test-model".
    assistant_messages = messages.select { |m| m.role == "assistant" }
    expect(assistant_messages).to all(satisfy { |m| m.metadata["model"] == "test-model" })

    # MCP session was established with the right tools
    mcp_session = loop_record.mcp_sessions.find_by(mcp_name: "main")
    expect(mcp_session).to be_present
    expect(mcp_session.mcp_tools.pluck(:name)).to match_array(%w[list_files read_file write_file shell])

    # All 4 tool calls happened in correct order
    tool_calls = mcp.requests.select { |r| r["method"] == "tools/call" }
    expect(tool_calls.map { |r| r.dig("params", "name") }).to eq(%w[list_files write_file shell read_file])

    # X-Workspace-Id was sent on every request to MCP
    expect(mcp.observed_headers).to all(include("X-Workspace-Id" => TestAgent::WORKSPACE_ID))

    # HITL: user provides follow-up feedback, agent resumes and replies
    llm.set_answer(/single quotes/, {
      role: "assistant",
      content: "Done, changed double quotes to single quotes."
    })

    loop_record.messages.create!(role: "user", content: "change double quotes to single quotes")

    agent = TestAgent.new(loop_record)
    expect(agent.resume!).to be true

    loop_record.reload
    expect(loop_record.status).to eq("completed")
    expect(loop_record.messages.order(:id).last.content).to eq("Done, changed double quotes to single quotes.")
  end

  it "executes multiple tools from one assistant turn (parallel default)" do
    stub_ordered_batch

    loop_record = TestAgent.start!(subject: nil, message: "Do the task")

    requests = mcp.requests.select { |request| request["method"] == "tools/call" }
    expect(requests.map { |request| request.dig("params", "name") }).to match_array(%w[list_files write_file shell])
    expect(loop_record.reload.status).to eq("completed")
    expect(loop_record.messages.where(role: :tool).order(:id).pluck(:content)).to match_array(
      [ "input.txt", "File written: main.rb", "hello_world" ]
    )
  end

  it "executes multiple tools one at a time when sequential_tool_calls? is true" do
    stub_ordered_batch

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", sequential_tool_calls: true)

    requests = mcp.requests.select { |request| request["method"] == "tools/call" }
    expect(requests.map { |request| request.dig("params", "name") }).to eq(%w[list_files write_file shell])
    expect(loop_record.reload.status).to eq("completed")
    expect(loop_record.messages.where(role: :tool).order(:id).pluck(:content)).to eq(
      [ "input.txt", "File written: main.rb", "hello_world" ]
    )
  end

  private

  def stub_ordered_batch
    llm.clear_answers
    llm.set_answer(/Do the task/, {
      role: "assistant",
      content: "Running a batch.",
      tool_calls: [
        tc("ordered_1", "list_files", {}),
        tc("ordered_2", "write_file", { path: "main.rb", content: "puts 'hello_world'" }),
        tc("ordered_3", "shell", { command: "ruby main.rb" })
      ]
    })
    llm.set_answer(/hello_world/, { role: "assistant", content: "Batch complete." })
  end

  def tool(name, description, **properties)
    {
      "name"        => name,
      "description" => description,
      "inputSchema" => { "type" => "object", "properties" => properties.transform_values(&:stringify_keys) }
    }
  end

  def tc(id, name, args)
    { id: id, type: "function", function: { name: name, arguments: args.to_json } }
  end
end
