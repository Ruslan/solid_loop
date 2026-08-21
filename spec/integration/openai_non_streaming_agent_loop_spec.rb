require "rails_helper"

RSpec.describe "TestAgent full loop with OpenAI dialect, non-streaming", type: :integration do
  let(:llm_url)   { "http://llm.local" }
  let(:api_token) { "test-token" }
  let(:mcp_url)   { ENV.fetch("TEST_MCP_URL", "http://mcp.local") }

  let(:llm) { StreamingLlmEmulator.new(llm_url, api_token) }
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
      role: "assistant",
      content: "I'll check what files are available.",
      tool_calls: [ tc("call_01", "list_files", {}) ]
    })

    # Turn 2: sees input.txt → writes main.rb
    llm.set_answer(/input\.txt/, {
      role: "assistant",
      content: "I see input.txt. Writing a Ruby script.",
      tool_calls: [ tc("call_02", "write_file", { path: "main.rb", content: "puts 'hello_world'" }) ]
    })

    # Turn 3: file written → runs it
    llm.set_answer(/File written/, {
      role: "assistant",
      content: "Running the script.",
      tool_calls: [ tc("call_03", "shell", { command: "ruby main.rb" }) ]
    })

    # Turn 4: sees output → reads result file
    llm.set_answer(/hello_world/, {
      role: "assistant",
      content: "Script ran successfully. Reading output.",
      tool_calls: [ tc("call_04", "read_file", { path: "output.txt" }) ]
    })

    # Turn 5: final answer
    llm.set_answer(/hello_world/, {
      role: "assistant",
      content: "Task completed, output.txt created."
    })
  end

  after do
    ActiveJob::Base.queue_adapter = :test
  end

  it "executes the full agent cycle via OpenAI non-streaming: list → write → shell → read → done" do
    loop_record = TestAgent.start!(
      subject:   nil,
      message:   "Do the task",
      streaming: false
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

    # LLM received non-streaming request (stream: false, not SSE)
    expect(llm.requests.first).to include("stream" => false, "messages" => be_an(Array))
  end

  context "with reasoning_content" do
    it "preserves reasoning_content on the assistant message" do
      llm.prepend_answer(/Do the task/, {
        role: "assistant",
        reasoning_content: "I need to list files first.",
        content: "Let me check what's here.",
        tool_calls: [ tc("call_r1", "list_files", {}) ]
      })
      llm.prepend_answer(/input\.txt/, {
        role: "assistant",
        content: "Done."
      })

      loop_record = TestAgent.start!(
        subject: nil, message: "Do the task", streaming: false
      )
      loop_record.reload

      expect(loop_record.error_message).to be_nil
      first_assistant = loop_record.messages.where(role: "assistant").order(:id).first
      expect(first_assistant.reasoning_content).to eq("I need to list files first.")
    end

    it "sends past reasoning back in its own field, not welded into content" do
      llm.prepend_answer(/Do the task/, {
        role: "assistant",
        reasoning_content: "I need to list files first.",
        content: "Let me check what's here.",
        tool_calls: [ tc("call_r1", "list_files", {}) ]
      })
      llm.prepend_answer(/input\.txt/, {
        role: "assistant",
        content: "Done."
      })

      TestAgent.start!(subject: nil, message: "Do the task", streaming: false)

      second_turn = llm.requests.last["messages"]
      assistant = second_turn.find { |m| m["role"] == "assistant" }

      expect(assistant["reasoning_content"]).to eq("I need to list files first.")
      expect(assistant["content"]).to eq("Let me check what's here.")
      expect(second_turn.to_json).not_to include("<think>")
    end

    it "records what the prompt spent carrying earlier reasoning" do
      llm.prepend_answer(/Do the task/, {
        role: "assistant",
        reasoning_content: "I need to list files first.",
        content: "Let me check what's here.",
        tool_calls: [ tc("call_r1", "list_files", {}) ]
      })
      llm.prepend_answer(/input\.txt/, {
        role: "assistant",
        content: "Done."
      })

      loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)

      assistants = loop_record.reload.messages.where(role: "assistant").order(:id).to_a
      expect(assistants.first.metadata["reasoning_carried"]).to be_nil
      expect(assistants.last.metadata["reasoning_carried"]).to eq(
        "messages" => 1,
        "chars" => "I need to list files first.".length,
        "inline_chars" => 0,
        "tokens_est" => "I need to list files first.".length / 4
      )
    end
  end

  context "with llama-style timings" do
    it "parses usage from timings when usage is absent" do
      llm.prepend_answer(/Do the task/, {
        role: "assistant",
        content: "Done.",
        usage: nil,
        timings: {
          "prompt_n" => 12,
          "predicted_n" => 7,
          "cache_n" => 3,
          "predicted_per_second" => 45.678
        }
      })

      loop_record = TestAgent.start!(
        subject: nil,
        message: "Do the task",
        streaming: false
      )
      loop_record.reload

      assistant = loop_record.messages.where(role: "assistant").order(:id).last
      # prompt_n (12) is only what llama.cpp had to process; cache_n (3) was
      # served from its prompt cache, so the prompt is 15.
      expect(assistant.tokens_prompt).to eq(15)
      expect(assistant.tokens_completion).to eq(7)
      expect(assistant.tokens_total).to eq(22)
      expect(assistant.tokens_prompt_cached).to eq(3)
      expect(assistant.tokens_prompt_cached).to be <= assistant.tokens_prompt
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
