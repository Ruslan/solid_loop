require "rails_helper"

RSpec.describe "SolidLoop admin UI smoke test", type: :request do
  include ActiveJob::TestHelper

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
    ActiveJob::Base.queue_adapter = :test
    clear_enqueued_jobs
    clear_performed_jobs

    llm
    mcp

    mcp.set_tool_result("list_files", "input.txt")
    mcp.set_tool_result("write_file", "File written: main.rb")
    mcp.set_tool_result("shell", "hello_world")
    mcp.set_tool_result("read_file", "hello_world")

    llm.set_answer(/Do the task/, {
      role: "assistant",
      content: "I'll write a Ruby script.",
      tool_calls: [ tc("list_files_1", "list_files", {}) ]
    })
    llm.set_answer(/input\.txt/, {
      role: "assistant",
      content: "Creating main.rb.",
      tool_calls: [ tc("write_file_1", "write_file", { path: "main.rb", content: "puts 'hello_world'" }) ]
    })
    llm.set_answer(/File written/, {
      role: "assistant",
      content: "Running main.rb.",
      tool_calls: [ tc("shell_1", "shell", { command: "ruby main.rb" }) ]
    })
    llm.set_answer(/hello_world/, {
      role: "assistant",
      content: "Script produced output. Reading output.txt.",
      tool_calls: [ tc("read_file_1", "read_file", { path: "output.txt" }) ]
    })
    llm.set_answer(/hello_world/, {
      role: "assistant",
      content: "Task completed, output.txt created."
    })
  end

  after do
    clear_enqueued_jobs
    clear_performed_jobs
    ActiveJob::Base.queue_adapter = :test
  end

  it "renders all main admin pages for a populated loop without 500s" do
    loop_record = nil

    perform_enqueued_jobs do
      loop_record = TestAgent.start!(subject: nil, message: "Do the task")
    end

    wait_for_terminal_status(loop_record)

    expect(loop_record.status).to eq("completed")

    assistant_message = loop_record.messages.where(role: "assistant").order(:id).last
    tool_call = loop_record.tool_calls.order(:id).first
    mcp_session = loop_record.mcp_sessions.order(:id).first
    mcp_tool = loop_record.mcp_tools.order(:id).first
    event = loop_record.events.order(:id).first

    expect(assistant_message).to be_present
    expect(tool_call).to be_present
    expect(mcp_session).to be_present
    expect(mcp_tool).to be_present
    expect(event).to be_present

    expect_page("/solid_loop", "Dashboard")
    expect_json("/solid_loop/dashboard/stats", [ "summary", "llm_calls", "tool_calls" ])
    expect_json("/solid_loop/dashboard/stats?period=day", [ "summary", "llm_calls", "tool_calls" ])
    expect_json("/solid_loop/dashboard/stats?period=week", [ "summary", "llm_calls", "tool_calls" ])

    expect_page("/solid_loop/loops", [ "Loops", loop_record.id.to_s, "TestAgent" ])
    expect_page("/solid_loop/loops?page=2", "Loops")
    expect_page("/solid_loop/loops/#{loop_record.id}", [ "Loop ##{loop_record.id}", "Task completed, output.txt created." ])

    patch "/solid_loop/loops/#{loop_record.id}/observe"
    expect(response).to redirect_to("/solid_loop/loops/#{loop_record.id}")
    expect(loop_record.reload.observe_enabled).to eq(true)

    patch "/solid_loop/loops/#{loop_record.id}/freeze"
    expect(response).to redirect_to("/solid_loop/loops/#{loop_record.id}")
    loop_record.reload
    expect(loop_record.status).to eq("completed")
    expect(loop_record.frozen_at).to be_present

    patch "/solid_loop/loops/#{loop_record.id}/unfreeze"
    expect(response).to redirect_to("/solid_loop/loops/#{loop_record.id}")
    expect(loop_record.reload.frozen_at).to be_nil

    patch "/solid_loop/loops/#{loop_record.id}/force_stop"
    expect(response).to redirect_to("/solid_loop/loops/#{loop_record.id}")
    loop_record.reload
    expect(loop_record.status).to eq("completed")
    expect(loop_record.error_message).to be_nil

    expect_page("/solid_loop/messages", [ "Messages", assistant_message.id.to_s ])
    expect_page("/solid_loop/messages/#{assistant_message.id}", [ "Message ##{assistant_message.id}", "Task completed, output.txt created." ])

    expect_page("/solid_loop/tool_calls", [ "Tool Calls", tool_call.function_name ])
    expect_page("/solid_loop/tool_calls/#{tool_call.id}", [ "Tool Call ##{tool_call.id}", tool_call.function_name ])

    expect_page("/solid_loop/mcp_sessions", [ "MCP Sessions", mcp_session.mcp_name, mcp_session.session_id ])
    expect_page("/solid_loop/mcp_sessions/#{mcp_session.id}", [ "MCP Session ##{mcp_session.id}", mcp_session.mcp_name, mcp_session.session_id ])

    expect_page("/solid_loop/mcp_tools", [ "MCP Tools", mcp_tool.name ])
    expect_page("/solid_loop/mcp_tools/#{mcp_tool.id}", [ "MCP Tool ##{mcp_tool.id}", mcp_tool.name ])

    expect_page("/solid_loop/events", [ "Events", event.name ])
    expect_page("/solid_loop/events/#{event.id}", [ "Event ##{event.id}", event.name ])

    # loops_controller: loop_id search → redirect to show
    get "/solid_loop/loops?loop_id=#{loop_record.id}"
    expect(response).to redirect_to("/solid_loop/loops/#{loop_record.id}")

    # loops_controller: loop_id not found → stay on filtered index
    get "/solid_loop/loops?loop_id=999999"
    expect(response).to have_http_status(:ok)

    # tool_calls filtered by loop_id
    expect_page("/solid_loop/tool_calls?loop_id=#{loop_record.id}", tool_call.function_name)
    expect_page("/solid_loop/tool_calls?function_name=#{tool_call.function_name}", tool_call.function_name)
    expect_page("/solid_loop/tool_calls?success=success", tool_call.function_name)

    # events filtered by loop_id and name
    expect_page("/solid_loop/events?loop_id=#{loop_record.id}", event.name)
    expect_page("/solid_loop/events?name=#{event.name}", event.name)
    expect_page("/solid_loop/events?eventable_type=#{CGI.escape(event.eventable_type)}", event.name)

    # messages filtered by loop_id/role and helper flags
    expect_page("/solid_loop/messages?loop_id=#{loop_record.id}&role=assistant", assistant_message.id.to_s)
    expect_page("/solid_loop/messages?has_tool_call=1", "Messages")
    expect_page("/solid_loop/messages?has_reasoning=1", "Messages")

    # mcp index filters
    expect_page("/solid_loop/mcp_sessions?mcp_name=#{mcp_session.mcp_name}", mcp_session.mcp_name)
    expect_page("/solid_loop/mcp_sessions?session_id=#{mcp_session.session_id}", mcp_session.session_id)
    expect_page("/solid_loop/mcp_tools?name=#{mcp_tool.name}", mcp_tool.name)
    expect_page("/solid_loop/mcp_tools?mcp_session_id=#{mcp_session.id}", mcp_tool.name)

    # mcp_sessions inspector
    expect_page("/solid_loop/mcp_sessions/#{mcp_session.id}/inspector", mcp_tool.name)

    # inspector with explicit tool_name
    expect_page(
      "/solid_loop/mcp_sessions/#{mcp_session.id}/inspector?tool_name=#{mcp_tool.name}",
      mcp_tool.name
    )

    # inspector with replay_tool_call_id pre-fills arguments
    expect_page(
      "/solid_loop/mcp_sessions/#{mcp_session.id}/inspector?replay_tool_call_id=#{tool_call.id}",
      mcp_tool.name
    )

    # run_tool executes a live MCP call through the inspector
    post "/solid_loop/mcp_sessions/#{mcp_session.id}/run_tool.turbo_stream",
         params: { tool_name: mcp_tool.name, arguments: {} },
         headers: { "Accept" => "text/vnd.turbo-stream.html" }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("turbo-stream")
    expect(response.body).to include("input.txt")
    expect(response.body).to include("Duration:")
  end

  private

  def expect_page(path, expected_strings)
    get path

    expect(response).to have_http_status(:ok)

    Array(expected_strings).each do |text|
      expect(response.body).to include(text)
    end
  end

  def expect_json(path, expected_keys)
    get path

    expect(response).to have_http_status(:ok)

    payload = JSON.parse(response.body)
    expected_keys.each do |key|
      expect(payload).to have_key(key)
    end
  end

  def wait_for_terminal_status(loop_record)
    20.times do
      loop_record.reload
      return if loop_record.completed? || loop_record.failed?

      sleep 0.05
    end

    loop_record.reload
  end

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
