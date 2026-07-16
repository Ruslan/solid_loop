require "rails_helper"

RSpec.describe SolidLoop::Mcp::HttpTransport do
  let(:url) { "http://mcp.example.test" }
  let(:tools) do
    [ { "name" => "echo", "description" => "Echoes input", "inputSchema" => { "type" => "object" } } ]
  end
  let!(:emulator) { McpEmulator.new(url, tools: tools) }

  before { emulator.set_tool_result("echo", "echoed") }

  def build_envelope(method, params = {})
    { jsonrpc: "2.0", id: SecureRandom.uuid, method: method, params: params }
  end

  def initialize_envelope
    build_envelope("initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "solid_loop" } })
  end

  it_behaves_like "a solid_loop mcp transport" do
    let(:transport) { described_class.new(url: url) }
    let(:known_tool_name) { "echo" }
    let(:transport_failure) do
      lambda {
        stub_request(:post, /#{Regexp.escape(url)}/).to_timeout
        nil # the failure is arranged in place; keep using `transport`
      }
    end
  end

  describe "#deliver" do
    subject(:transport) do
      described_class.new(url: url, token: "secret-token", headers: { "X-Workspace-Id" => "ws-1" })
    end

    it "maps the Mcp-Session-Id response header to Result#session_id" do
      result = transport.deliver(initialize_envelope)

      expect(result.session_id).to match(/\Amcp-session-/)
      expect(result.body.dig("result", "protocolVersion")).to eq("2024-11-05")
    end

    it "sends bearer token, custom headers, and the session id header" do
      session_id = transport.deliver(initialize_envelope).session_id
      transport.deliver(build_envelope("tools/list"), session_id: session_id)

      headers = emulator.observed_headers.last
      expect(headers["Authorization"]).to eq("Bearer secret-token")
      expect(headers["X-Workspace-Id"]).to eq("ws-1")
      expect(headers["Mcp-Session-Id"]).to eq(session_id)
    end

    it "omits the session id header when session_id is nil" do
      transport.deliver(initialize_envelope)

      expect(emulator.observed_headers.last).not_to have_key("Mcp-Session-Id")
    end

    it "returns HTTP failures as a Result with the error status, without raising" do
      session_id = transport.deliver(initialize_envelope).session_id
      emulator.expire_session_on_next_tool_call!

      payload = build_envelope("tools/call", { name: "echo", arguments: {} })
      result  = transport.deliver(payload, session_id: session_id)

      expect(result.status).to eq(401)
      expect(result.raw_request).to eq(payload)
      expect(result.raw_response).to be_present
    end

    it "wraps connection-level failures in SolidLoop::McpError" do
      stub_request(:post, /#{Regexp.escape(url)}/).to_timeout

      expect {
        transport.deliver(build_envelope("tools/list"), session_id: "sess-1")
      }.to raise_error(SolidLoop::McpError, /MCP transport error/)
    end
  end
end
