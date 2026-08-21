require "rails_helper"

RSpec.describe "TestAgent error and recovery flows", type: :integration do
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
  end

  after do
    ActiveJob::Base.queue_adapter = :test
  end

  it "marks the loop failed when the LLM returns HTTP 500 on every attempt" do
    llm
    mcp
    # 500 is transient by default, so the adapter retries; the loop may only fail
    # once every attempt has been spent. One more error than there are retries.
    allow(SolidLoop.config).to receive(:llm_retry_base_delay).and_return(0.01)
    attempts = SolidLoop.config.llm_retries + 1
    llm.set_error_response(500, { error: "provider failure" }, times: attempts)

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload

    expect(loop_record.status).to eq("failed")
    expect(loop_record.error_message).to include("HTTP 500")
    expect(loop_record.error_message).to include("provider failure")
    expect(llm.requests.size).to eq(attempts)
  end

  it "persists the failing 403 response (status, headers, body) in the wire-log Event and error_message, with request credentials redacted" do
    mcp
    stub_request(:post, "#{llm_url}/v1/chat/completions")
      .with(headers: { "Authorization" => "Bearer #{api_token}" })
      .to_return(
        status: 403,
        body: { error: { message: "flagged: your request was blocked", code: 403 } }.to_json,
        headers: {
          "Content-Type" => "application/json",
          "X-Request-Id" => "req_abc123",
          "X-RateLimit-Remaining" => "0"
        }
      )

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload

    # (d) still fails as before
    expect(loop_record.status).to eq("failed")

    # (b) error_message includes the provider's body text (not just "HTTP 403: ")
    expect(loop_record.error_message).to include("HTTP 403")
    expect(loop_record.error_message).to include("flagged: your request was blocked")

    event = loop_record.events.where(name: "llm_completion").order(:id).last
    expect(event).to be_present

    # (a) persisted Event captures response status, headers and body
    expect(event.response_data["http_status"]).to eq(403)
    expect(event.response_data["response_body"]).to include("flagged: your request was blocked")
    expect(event.response_data["response_headers"]).to include("x-request-id" => "req_abc123")
    expect(event.response_data["response_headers"]).to include("x-ratelimit-remaining" => "0")

    # ...and the wire log still shows the request/response envelope
    expect(event.log).to include("Status 403")
    expect(event.log).to include("flagged: your request was blocked")

    # (c) request credentials are redacted in the persisted headers and wire log
    expect(event.headers["Authorization"]).to eq("[REDACTED]")
    expect(event.log).to include("Authorization: [REDACTED]")
    expect(event.headers.to_json + event.log).not_to include(api_token)
  end

  it "captures the streaming 403 body that the adapter drains via on_data (the 'HTTP 403: <empty>' bug)" do
    mcp
    stub_request(:post, "#{llm_url}/v1/chat/completions")
      .with(headers: { "Authorization" => "Bearer #{api_token}" })
      .to_return(
        status: 403,
        body: { error: { message: "flagged: blocked while streaming", code: 403 } }.to_json,
        headers: { "Content-Type" => "application/json" }
      )

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: true)
    loop_record.reload

    expect(loop_record.status).to eq("failed")
    # Before the fix this was exactly "HTTP 403: " (empty after the colon).
    expect(loop_record.error_message).to include("flagged: blocked while streaming")

    event = loop_record.events.where(name: "llm_completion").order(:id).last
    expect(event.response_data["http_status"]).to eq(403)
    expect(event.response_data["response_body"]).to include("flagged: blocked while streaming")
  end

  it "captures a connection failure in the wire-log Event even though no response arrives" do
    mcp
    stub_request(:post, "#{llm_url}/v1/chat/completions")
      .with(headers: { "Authorization" => "Bearer #{api_token}" })
      .to_raise(Faraday::ConnectionFailed.new("connection refused"))

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload

    expect(loop_record.status).to eq("failed")
    expect(loop_record.error_message).to include("connection refused")

    event = loop_record.events.where(name: "llm_completion").order(:id).last
    expect(event.response_data["error"]).to include("Faraday::ConnectionFailed")
    expect(event.response_data["error"]).to include("connection refused")
    # request context (url/method/redacted headers) is still persisted for debugging
    expect(event.http_method).to eq("POST")
    expect(event.headers["Authorization"]).to eq("[REDACTED]")
  end

  it "marks the loop completed for context limit HTTP 400 responses" do
    llm
    mcp
    llm.set_error_response(400, { error: { message: "maximum context length exceeded" } })

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload

    expect(loop_record.status).to eq("completed")
    expect(loop_record.error_message).to include("Context limit reached")
    expect(loop_record.error_message).to include("maximum context length")
  end

  it "passes MCP tool errors back through the loop and lets the LLM recover" do
    llm
    mcp
    mcp.set_tool_call_error("list_files", "Permission denied")

    llm.set_answer(/Do the task/, {
      role: "assistant",
      content: "I need to inspect the workspace first.",
      tool_calls: [ tc("call_list_files", "list_files", {}) ]
    })
    llm.set_answer(/Permission denied/, {
      role: "assistant",
      content: "I couldn't access files. Task aborted."
    })

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload

    expect(loop_record.status).to eq("completed")

    tool_message = loop_record.messages.where(role: "tool").order(:id).last
    expect(tool_message.content).to include("Permission denied")

    final_message = loop_record.messages.where(role: "assistant").order(:id).last
    expect(final_message.content).to eq("I couldn't access files. Task aborted.")
  end

  it "returns a readable tool error and lets the LLM repair invalid JSON arguments" do
    llm
    mcp
    mcp.set_tool_result("list_files", "input.txt")

    llm.set_answer(/Do the task/, {
      choices: [
        {
          index: 0,
          message: {
            role: "assistant",
            content: "I need to inspect the workspace first.",
            tool_calls: [
              {
                id: "call_list_files",
                type: "function",
                function: {
                  name: "list_files",
                  arguments: "{"
                }
              }
            ]
          },
          finish_reason: "tool_calls"
        }
      ]
    })
    llm.set_answer(/Tool call rejected: `list_files`/, {
      role: "assistant",
      content: "Thanks, I fixed the tool call.",
      tool_calls: [ tc("call_list_files_retry", "list_files", {}) ]
    })
    llm.set_answer(/input\.txt/, {
      role: "assistant",
      content: "I recovered and completed the task."
    })

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload

    expect(loop_record.status).to eq("completed")

    assistant_messages = loop_record.messages.where(role: "assistant").order(:id).to_a
    expect(assistant_messages.first.tool_calls).to be_empty
    expect(assistant_messages.last.content).to eq("I recovered and completed the task.")

    tool_messages = loop_record.messages.where(role: "tool").order(:id).to_a
    expect(tool_messages.first.content).to include("Tool call rejected: `list_files`")
    expect(tool_messages.first.content).to include("valid JSON")
    expect(tool_messages.last.content).to eq("input.txt")

    tool_calls = mcp.requests.select { |request| request["method"] == "tools/call" }
    expect(tool_calls.map { |request| request.dig("params", "name") }).to eq([ "list_files" ])
  end

  it "returns the available tools when the LLM requests a missing tool and then recovers" do
    llm
    mcp

    llm.set_answer(/Do the task/, {
      role: "assistant",
      content: "I should call a tool.",
      tool_calls: [ tc("call_missing_tool", "delete_everything", {}) ]
    })
    llm.set_answer(/Available tools:/, {
      role: "assistant",
      content: "Understood, I will use a valid tool.",
      tool_calls: [ tc("call_list_files", "list_files", {}) ]
    })
    llm.set_answer(/input\.txt/, {
      role: "assistant",
      content: "I used the right tool and finished."
    })

    mcp.set_tool_result("list_files", "input.txt")

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload

    expect(loop_record.status).to eq("completed")

    tool_messages = loop_record.messages.where(role: "tool").order(:id).to_a
    expect(tool_messages.first.content).to include("Tool call rejected: `delete_everything`")
    expect(tool_messages.first.content).to include("Available tools:")
    expect(tool_messages.first.content).to include("list_files")
    expect(tool_messages.last.content).to eq("input.txt")

    final_message = loop_record.messages.where(role: "assistant").order(:id).last
    expect(final_message.content).to eq("I used the right tool and finished.")
  end

  it "re-initializes the MCP session and retries when the session expires mid-loop" do
    llm
    mcp
    mcp.set_tool_result("list_files", "input.txt")
    mcp.expire_session_on_next_tool_call!

    llm.set_answer(/Do the task/, {
      role: "assistant",
      content: "I need to inspect the workspace first.",
      tool_calls: [ tc("call_list_files", "list_files", {}) ]
    })
    llm.set_answer(/input\.txt/, {
      role: "assistant",
      content: "Recovered and completed."
    })

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload

    expect(loop_record.status).to eq("completed")
    expect(loop_record.messages.where(role: "tool").order(:id).last.content).to eq("input.txt")

    tool_calls = mcp.requests.select { |request| request["method"] == "tools/call" }
    initialize_calls = mcp.requests.select { |request| request["method"] == "initialize" }

    expect(tool_calls.size).to eq(2)
    expect(initialize_calls.size).to eq(2)
  end

  # `ActiveJob::TestHelper` is scoped to this one example rather than the whole
  # file: on Rails 7.1 its `before_setup` re-applies the TEST adapter and beats
  # the outer `before`'s `:inline`, so every example that needs a job to run
  # synchronously would silently enqueue and never execute. 7.2 changed the
  # ordering, which is why only 7.1 saw it.
  context "when the job must be performed separately from the enqueue" do
    include ActiveJob::TestHelper

    it "fails when MCP server is missing required tools" do
      # The worker's failure must not roll back start! — run the job the way an
      # async same-DB backend would: enqueued atomically, performed separately.
      ActiveJob::Base.queue_adapter = :test
      llm
      McpEmulator.new(mcp_url,
        required_headers: { "X-Workspace-Id" => TestAgent::WORKSPACE_ID },
        tools: [ tool("list_files", "Lists files in the working directory") ]  # missing read_file, write_file, shell
      )

      loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)

      expect {
        perform_enqueued_jobs
      }.to raise_error(RuntimeError, /Required MCP tools missing/)

      loop_record.reload
      expect(loop_record.status).to eq("failed")
      expect(loop_record.error_message).to include("read_file")
      expect(loop_record.error_message).to include("write_file")
      expect(loop_record.error_message).to include("shell")
    end
  end

  it "refreshes and updates existing MCP tools when always_refresh_mcp is set" do
    llm
    mcp
    mcp.set_tool_result("list_files", "input.txt")

    llm.set_answer(/Do the task/, {
      role: "assistant",
      content: "Listing files.",
      tool_calls: [ tc("list_1", "list_files", {}) ]
    })
    llm.set_answer(/input\.txt/, {
      role: "assistant",
      content: "Done."
    })

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false, always_refresh_mcp: true)
    loop_record.reload

    expect(loop_record.status).to eq("completed")
    # Tools were refreshed on every turn — update path exercised
    initialize_calls = mcp.requests.select { |r| r["method"] == "initialize" }
    expect(initialize_calls.size).to eq(1)
    list_calls = mcp.requests.select { |r| r["method"] == "tools/list" }
    expect(list_calls.size).to be >= 2
  end

  it "returns toolset tool exceptions to the LLM as isError content and lets it recover" do
    llm
    mcp

    llm.set_answer(/Do the task/, {
      role: "assistant",
      content: "I need to run the error tool.",
      tool_calls: [ tc("raise_1", "raise_error", {}) ]
    })
    llm.set_answer(/Simulated tool failure/, {
      role: "assistant",
      content: "The tool failed, wrapping up without it."
    })

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload

    expect(loop_record.status).to eq("completed")

    tool_message = loop_record.messages.where(role: "tool").order(:id).last
    expect(tool_message.content).to include("Simulated tool failure")

    tool_call = loop_record.tool_calls.find_by!(function_name: "raise_error")
    expect(tool_call.is_success).to be(false)
    expect(tool_call.executed_at).to be_present

    final_message = loop_record.messages.where(role: "assistant").order(:id).last
    expect(final_message.content).to eq("The tool failed, wrapping up without it.")
  end

  it "handles duplicate tool_call_ids after message compaction (is_hidden)" do
    llm
    mcp
    mcp.set_tool_result("list_files", "input.txt")

    # First iteration
    llm.set_answer(/Do the task/, {
      role: "assistant",
      content: "Listing files.",
      tool_calls: [ tc("call_xyz_1", "list_files", {}) ]
    })
    llm.set_answer(/input\.txt/, {
      role: "assistant",
      content: "First run done."
    })

    loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    loop_record.reload
    expect(loop_record.status).to eq("completed")

    # Compact: hide all first-iteration messages (LLM will no longer see them)
    loop_record.messages.update_all(is_hidden: true)

    # Second iteration — LLM doesn't see previous messages, generates same tool_call_id
    mcp.set_tool_result("list_files", "files.txt")

    llm.set_answer(/do it again/i, {
      role: "assistant",
      content: "Listing files again.",
      tool_calls: [ tc("call_xyz_1", "list_files", {}) ]  # same id — LLM has no memory of previous
    })
    llm.set_answer(/files\.txt/, {
      role: "assistant",
      content: "Second run done."
    })

    loop_record.messages.create!(role: "user", content: "Do it again")
    TestAgent.new(loop_record).resume!
    loop_record.reload

    # Without the `where("id > ?", message.id)` fix the old hidden tool message
    # would be counted → tool_messages_count(2) != tc_ids.size(1) → loop stuck in "running"
    expect(loop_record.status).to eq("completed")

    visible_tool_messages = loop_record.messages.where(role: "tool", is_hidden: false).order(:id)
    expect(visible_tool_messages.count).to eq(1)
    expect(visible_tool_messages.first.content).to eq("files.txt")

    expect(loop_record.messages.where(is_hidden: false).order(:id).last.content).to eq("Second run done.")
  end

  it "fails gracefully when the LLM request raises a Faraday timeout" do
    mcp
    stub_request(:post, "#{llm_url}/v1/chat/completions")
      .with(headers: { "Authorization" => "Bearer #{api_token}" })
      .to_raise(Faraday::TimeoutError.new("execution expired"))

    loop_record = nil

    expect {
      loop_record = TestAgent.start!(subject: nil, message: "Do the task", streaming: false)
    }.not_to raise_error

    loop_record.reload

    expect(loop_record.status).to eq("failed")
    expect(loop_record.error_message).to include("Faraday::TimeoutError")
    expect(loop_record.error_message).to include("execution expired")
  end

  private

  def tool(name, description, **properties)
    {
      "name" => name,
      "description" => description,
      "inputSchema" => { "type" => "object", "properties" => properties.transform_values(&:stringify_keys) }
    }
  end

  def tc(id, name, args)
    { id: id, type: "function", function: { name: name, arguments: args.to_json } }
  end
end
