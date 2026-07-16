require "rails_helper"

RSpec.describe SolidLoop::McpClient do
  # Minimal in-memory transport: records delivered payloads and replays canned results.
  let(:fake_transport_class) do
    Class.new do
      include SolidLoop::Mcp::Transport

      attr_reader :deliveries

      def initialize(results)
        @results = results
        @deliveries = []
      end

      def deliver(payload, session_id: nil, context: nil)
        @deliveries << { payload: payload, session_id: session_id }
        result = @results.shift
        raise result[:raise] if result[:raise]

        SolidLoop::Mcp::Result.new(raw_request: payload, **result)
      end
    end
  end

  def result_attrs(body:, session_id: nil, status: 200)
    { body: body, session_id: session_id, raw_response: body, status: status }
  end

  def client_with(results, **opts)
    described_class.new(transport: fake_transport_class.new(results), **opts)
  end

  describe "#initialize_session" do
    it "builds the initialize envelope and returns the transport's session id" do
      client = client_with([ result_attrs(body: { "result" => {} }, session_id: "sess-1") ])

      expect(client.initialize_session).to eq("sess-1")

      delivery = client.transport.deliveries.first
      expect(delivery[:session_id]).to be_nil
      expect(delivery[:payload][:method]).to eq("initialize")
      expect(delivery[:payload][:params][:clientInfo][:name]).to eq("solid_loop")
    end

    it "synthesizes a session id for a stateless transport" do
      client = client_with([ result_attrs(body: { "result" => {} }) ], stateless: true)

      expect(client.initialize_session).to be_a(String)
    end

    it "raises McpError when the transport is not stateless and no session id is returned" do
      client = client_with([ result_attrs(body: { "result" => {} }) ])

      expect { client.initialize_session }.to raise_error(SolidLoop::McpError, /Mcp-Session-Id/)
    end

    it "raises McpError on a failed status" do
      client = client_with([ result_attrs(body: { "error" => "nope" }, status: 500) ])

      expect { client.initialize_session }.to raise_error(SolidLoop::McpError, /Failed to initialize/)
    end
  end

  describe "#list_tools" do
    it "delivers tools/list with the session id and returns the tools array" do
      tools = [ { "name" => "echo" } ]
      client = client_with([ result_attrs(body: { "result" => { "tools" => tools } }) ])

      expect(client.list_tools("sess-1")).to eq(tools)
      expect(client.transport.deliveries.first).to include(session_id: "sess-1")
    end

    it "returns [] when the envelope has no tools" do
      client = client_with([ result_attrs(body: { "result" => {} }) ])

      expect(client.list_tools("sess-1")).to eq([])
    end

    it "returns [] for a non-Hash body instead of crashing" do
      client = client_with([ result_attrs(body: "plain text") ])

      expect(client.list_tools("sess-1")).to eq([])
    end

    it "raises McpError on a JSON-RPC protocol-error envelope with a 2xx status" do
      client = client_with([
        result_attrs(body: { "error" => { "code" => -32601, "message" => "Method not found" } })
      ])

      expect {
        client.list_tools("sess-1")
      }.to raise_error(SolidLoop::McpError, /protocol error -32601: Method not found/)
    end
  end

  describe "#call_tool" do
    it "joins text content items from the tool result" do
      body = { "result" => { "content" => [
        { "type" => "text", "text" => "line 1" },
        { "type" => "image", "data" => "..." },
        { "type" => "text", "text" => "line 2" }
      ] } }
      client = client_with([ result_attrs(body: body) ])

      expect(client.call_tool("sess-1", "echo", { "q" => 1 })).to eq("line 1\nline 2")

      payload = client.transport.deliveries.first[:payload]
      expect(payload[:method]).to eq("tools/call")
      expect(payload[:params]).to eq(name: "echo", arguments: { "q" => 1 })
    end

    it "includes _meta in the tools/call params when meta is given" do
      body = { "result" => { "content" => [ { "type" => "text", "text" => "ok" } ] } }
      client = client_with([ result_attrs(body: body) ])

      client.call_tool("sess-1", "echo", {}, meta: { "solidloop/idempotencyKey" => "solid_loop:tool_call:42" })

      payload = client.transport.deliveries.first[:payload]
      expect(payload[:params][:_meta]).to eq("solidloop/idempotencyKey" => "solid_loop:tool_call:42")
    end

    it "omits _meta when no meta is given" do
      body = { "result" => { "content" => [] } }
      client = client_with([ result_attrs(body: body) ])

      client.call_tool("sess-1", "echo", {})

      expect(client.transport.deliveries.first[:payload][:params]).not_to have_key(:_meta)
    end

    it "raises McpSessionInvalidError on a 401 status" do
      client = client_with([ result_attrs(body: { "error" => "expired" }, status: 401) ])

      expect {
        client.call_tool("sess-1", "echo", {})
      }.to raise_error(SolidLoop::McpSessionInvalidError, /Session sess-1 is invalid/)
    end

    it "raises McpSessionInvalidError on a 404 session-loss response" do
      client = client_with([ result_attrs(body: { "error" => "unknown session" }, status: 404) ])

      expect {
        client.call_tool("sess-1", "echo", {})
      }.to raise_error(SolidLoop::McpSessionInvalidError, /Session sess-1 is invalid/)
    end

    it "raises McpError on other failed statuses" do
      client = client_with([ result_attrs(body: { "error" => "boom" }, status: 500) ])

      expect {
        client.call_tool("sess-1", "echo", {})
      }.to raise_error(SolidLoop::McpError, /MCP Error \(HTTP 500\)/)
    end

    it "raises McpError on a protocol-error envelope (e.g. unknown tool from a toolset)" do
      client = client_with([
        result_attrs(body: { "error" => { "code" => -32602, "message" => "Unknown tool: nope" } })
      ])

      expect {
        client.call_tool("sess-1", "nope", {})
      }.to raise_error(SolidLoop::McpError, /protocol error -32602: Unknown tool: nope/)
    end

    it "returns a non-Hash body as text instead of crashing" do
      client = client_with([ result_attrs(body: "plain text") ])

      expect(client.call_tool("sess-1", "echo", {})).to eq("plain text")
    end

    it "exposes MCP isError from the last tool result" do
      body = { "result" => { "content" => [ { "type" => "text", "text" => "failed" } ], "isError" => true } }
      client = client_with([ result_attrs(body: body) ])

      expect(client.call_tool("sess-1", "echo", {})).to eq("failed")
      expect(client.last_tool_error?).to be(true)
    end
  end

  describe "#server_capabilities" do
    it "exposes the capabilities from the last initialize response" do
      body = { "result" => { "capabilities" => { "tools" => {}, "prompts" => {} } } }
      client = client_with([ result_attrs(body: body, session_id: "sess-1") ])

      client.initialize_session
      expect(client.server_capabilities).to eq("tools" => {}, "prompts" => {})
    end
  end

  describe "#list_prompts / #get_prompt" do
    it "delivers prompts/list with the session id and returns the prompts array" do
      prompts = [ { "name" => "audit" } ]
      client  = client_with([ result_attrs(body: { "result" => { "prompts" => prompts } }) ])

      expect(client.list_prompts("sess-1")).to eq(prompts)
      expect(client.transport.deliveries.first).to include(session_id: "sess-1")
      expect(client.transport.deliveries.first[:payload][:method]).to eq("prompts/list")
    end

    it "returns the prompt result with description and messages" do
      body = { "result" => { "description" => "Audit skeleton", "messages" => [] } }
      client = client_with([ result_attrs(body: body) ])

      expect(client.get_prompt("sess-1", "audit", { "period" => "Q1" }))
        .to eq("description" => "Audit skeleton", "messages" => [])

      payload = client.transport.deliveries.first[:payload]
      expect(payload[:method]).to eq("prompts/get")
      expect(payload[:params]).to eq(name: "audit", arguments: { "period" => "Q1" })
    end

    it "raises McpError on a protocol-error envelope (e.g. missing required argument)" do
      client = client_with([
        result_attrs(body: { "error" => { "code" => -32602, "message" => "Missing required" } })
      ])

      expect {
        client.get_prompt("sess-1", "audit")
      }.to raise_error(SolidLoop::McpError, /protocol error -32602/)
    end
  end

  describe "#list_resources / #read_resource" do
    it "delivers resources/list and returns the resources array" do
      resources = [ { "uri" => "file:///report.md", "name" => "Report" } ]
      client = client_with([ result_attrs(body: { "result" => { "resources" => resources } }) ])

      expect(client.list_resources("sess-1")).to eq(resources)
      expect(client.transport.deliveries.first[:payload][:method]).to eq("resources/list")
    end

    it "delivers resources/read with the uri and returns the contents array" do
      contents = [ { "uri" => "file:///report.md", "text" => "# Report" } ]
      client = client_with([ result_attrs(body: { "result" => { "contents" => contents } }) ])

      expect(client.read_resource("sess-1", "file:///report.md")).to eq(contents)

      payload = client.transport.deliveries.first[:payload]
      expect(payload[:method]).to eq("resources/read")
      expect(payload[:params]).to eq(uri: "file:///report.md")
    end

    it "raises McpError when the server does not support resources (-32601)" do
      client = client_with([
        result_attrs(body: { "error" => { "code" => -32601, "message" => "Method not found" } })
      ])

      expect { client.list_resources("sess-1") }.to raise_error(SolidLoop::McpError, /-32601/)
    end
  end

  describe "#last_result on transport failures" do
    it "is reset before each delivery so a raise never leaves a stale result behind" do
      client = client_with([
        result_attrs(body: { "result" => { "tools" => [] } }),
        { raise: SolidLoop::McpError.new("connection lost") }
      ])

      client.list_tools("sess-1")
      expect(client.last_result).to be_present

      expect { client.call_tool("sess-1", "echo", {}) }.to raise_error(SolidLoop::McpError, /connection lost/)
      expect(client.last_result).to be_nil
      expect(client.wire_log).to eq("No response captured")
    end
  end

  describe "#wire_log" do
    it "reports when nothing was delivered yet" do
      expect(client_with([]).wire_log).to eq("No response captured")
    end

    it "renders the raw request, status, and raw response of the last delivery" do
      client = client_with([ result_attrs(body: { "result" => { "tools" => [] } }) ])
      client.list_tools("sess-1")

      log = client.wire_log
      expect(log).to include("tools/list")
      expect(log).to include("status: 200")
      expect(log).to include('"tools"')
    end
  end
end
