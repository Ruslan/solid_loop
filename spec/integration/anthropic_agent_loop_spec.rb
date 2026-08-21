require "rails_helper"

RSpec.describe "TestAgent full loop with Anthropic dialect and MCP tools", type: :integration do
  let(:llm_url)   { "http://anthropic.local" }
  let(:api_token) { "anthropic-test-key" }
  let(:mcp_url)   { ENV.fetch("TEST_MCP_URL", "http://mcp.local") }

  let(:llm) { AnthropicLlmEmulator.new(llm_url, api_token) }
  let(:mcp) do
    McpEmulator.new(mcp_url, required_headers: { "X-Workspace-Id" => TestAgent::WORKSPACE_ID }, tools: [
      tool("list_files",  "Lists files in the working directory"),
      tool("read_file",   "Reads a file by path",   path: { type: "string" }),
      tool("write_file",  "Writes content to file", path: { type: "string" }, content: { type: "string" }),
      tool("shell",       "Runs a shell command",   command: { type: "string" })
    ])
  end

  before do
    WebMock.disable_net_connect!
    ActiveJob::Base.queue_adapter = :inline

    llm
    mcp

    mcp.set_tool_result("list_files",  "input.txt")
    mcp.set_tool_result("write_file",  "File written: main.rb")
    mcp.set_tool_result("shell",       "hello_world")
    mcp.set_tool_result("read_file",   "hello_world")

    # Turn 1: initial message → list files
    llm.set_answer(/Do the task/, {
      content: "I'll check what files are available.",
      tool_calls: [tc("toolu_01", "list_files", {})]
    })

    # Turn 2: sees input.txt → writes main.rb
    llm.set_answer(/input\.txt/, {
      content: "I see input.txt. Writing a Ruby script.",
      tool_calls: [tc("toolu_02", "write_file", { path: "main.rb", content: "puts 'hello_world'" })]
    })

    # Turn 3: file written → runs it
    llm.set_answer(/File written/, {
      content: "Running the script.",
      tool_calls: [tc("toolu_03", "shell", { command: "ruby main.rb" })]
    })

    # Turn 4: sees output → reads result file
    llm.set_answer(/hello_world/, {
      content: "Script ran successfully. Reading output.",
      tool_calls: [tc("toolu_04", "read_file", { path: "output.txt" })]
    })

    # Turn 5: final answer
    llm.set_answer(/hello_world/, {
      content: "Task completed, output.txt created."
    })
  end

  after do
    ActiveJob::Base.queue_adapter = :test
  end

  it "executes the full agent cycle via Anthropic dialect: list → write → shell → read → done" do
    loop_record = TestAgent.start!(
      subject: nil,
      message: "Do the task",
      dialect:   "anthropic",
      streaming: false,
      api_token: api_token,
      base_url:  llm_url,
      model:     "claude-3-5-sonnet-20241022"
    )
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

    # MCP session and tools created
    mcp_session = loop_record.mcp_sessions.find_by(mcp_name: "main")
    expect(mcp_session).to be_present
    expect(mcp_session.mcp_tools.pluck(:name)).to match_array(%w[list_files read_file write_file shell])

    # Correct tool call order
    tool_calls = mcp.requests.select { |r| r["method"] == "tools/call" }
    expect(tool_calls.map { |r| r.dig("params", "name") }).to eq(%w[list_files write_file shell read_file])

    # X-Workspace-Id sent in every request
    expect(mcp.observed_headers).to all(include("X-Workspace-Id" => TestAgent::WORKSPACE_ID))

    # LLM received Anthropic format (messages, not choices)
    expect(llm.requests.first).to include("messages")
    expect(llm.requests.first).not_to have_key("choices")
  end

  it "merges parallel tool results into a single Anthropic user message" do
    llm.clear_answers

    # LLM calls two tools in one response
    llm.set_answer(/Do the task/, {
      content: "I'll list files and write simultaneously.",
      tool_calls: [
        tc("toolu_p1", "list_files", {}),
        tc("toolu_p2", "write_file", { path: "main.rb", content: "puts 'hello'" })
      ]
    })
    # Both tool results arrive — emulator matches on concatenated content
    llm.set_answer(/input\.txt/, {
      content: "All done."
    })

    loop_record = TestAgent.start!(
      subject: nil, message: "Do the task",
      dialect: "anthropic", streaming: false,
      api_token: api_token, base_url: llm_url, model: "claude-3-5-sonnet-20241022"
    )
    loop_record.reload

    expect(loop_record.status).to eq("completed")

    # Two separate tool message records in DB
    expect(loop_record.messages.where(role: "tool").count).to eq(2)

    # But LLM received a single user message with two tool_result blocks
    # (without merge_tool_results fix this would be two consecutive user messages — Anthropic rejects that)
    second_request = llm.requests.last
    tool_result_user_msgs = second_request["messages"].select do |m|
      m["role"] == "user" &&
        m["content"].is_a?(Array) &&
        m["content"].any? { |b| b["type"] == "tool_result" }
    end

    expect(tool_result_user_msgs.count).to eq(1)
    expect(tool_result_user_msgs.first["content"].count).to eq(2)
    expect(tool_result_user_msgs.first["content"].map { |b| b["tool_use_id"] }).to match_array(%w[toolu_p1 toolu_p2])
  end

  context "with extended thinking (reasoning)" do
    it "preserves reasoning_content on the assistant message" do
      # Prepend so this answer wins over the outer before block's /Do the task/ answer
      llm.prepend_answer(/Do the task/, {
        reasoning: "I need to list files first to understand the workspace.",
        content:   "Let me check what's here.",
        tool_calls: [tc("toolu_r1", "list_files", {})]
      })
      llm.prepend_answer(/input\.txt/, {
        content: "Done."
      })

      loop_record = TestAgent.start!(
        subject: nil, message: "Do the task",
        dialect: "anthropic", streaming: false,
        api_token: api_token, base_url: llm_url, model: "claude-3-5-sonnet-20241022"
      )
      loop_record.reload

      expect(loop_record.error_message).to be_nil
      first_assistant = loop_record.messages.where(role: "assistant").order(:id).first
      expect(first_assistant.reasoning_content).to eq("I need to list files first to understand the workspace.")
    end

    it "stores the signature and replays a signed thinking block, not a <think> body" do
      llm.prepend_answer(/Do the task/, {
        reasoning: "I need to list files first.",
        signature: "sig-round-trip",
        content:   "Let me check what's here.",
        tool_calls: [tc("toolu_r1", "list_files", {})]
      })
      llm.prepend_answer(/input\.txt/, { content: "Done." })

      loop_record = TestAgent.start!(
        subject: nil, message: "Do the task",
        dialect: "anthropic", streaming: false,
        api_token: api_token, base_url: llm_url, model: "claude-3-5-sonnet-20241022"
      )
      loop_record.reload

      first_assistant = loop_record.messages.where(role: "assistant").order(:id).first
      expect(first_assistant.metadata["thought_signature"]).to eq("sig-round-trip")

      assistant_turn = llm.requests.last["messages"].find { |m| m["role"] == "assistant" }
      expect(assistant_turn["content"].first).to eq(
        "type" => "thinking", "thinking" => "I need to list files first.", "signature" => "sig-round-trip"
      )
      expect(llm.requests.last.to_json).not_to include("<think>")
    end

    it "sends no thinking block for a turn whose signature was never captured" do
      llm.prepend_answer(/Do the task/, {
        reasoning: "unsigned thinking",
        signature: "",
        content:   "Let me check what's here.",
        tool_calls: [tc("toolu_r1", "list_files", {})]
      })
      llm.prepend_answer(/input\.txt/, { content: "Done." })

      TestAgent.start!(
        subject: nil, message: "Do the task",
        dialect: "anthropic", streaming: false,
        api_token: api_token, base_url: llm_url, model: "claude-3-5-sonnet-20241022"
      )

      expect(llm.requests.last.to_json).not_to include("unsigned thinking")
    end
  end

  private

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
