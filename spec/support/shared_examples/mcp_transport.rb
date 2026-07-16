# Conformance examples for the SolidLoop::Mcp::Transport port
# (docs/guides/mcp_transports.md). Adapter authors verify their transport with:
#
#   it_behaves_like "a solid_loop mcp transport" do
#     let(:transport)       { described_class.new(...) }
#     let(:known_tool_name) { "echo" } # a tool the server exposes; calling it succeeds
#   end
#
# Optional lets:
#   tool_arguments      — arguments for known_tool_name (default: {})
#   stateless_transport — true when initialize never returns a session id (default: false)
#   transport_failure   — a proc arranging a transport-level failure (connection
#                         refused, timeout, dead process); it may either break
#                         `transport` in place and return nil, or return a
#                         separately-built failing transport. Afterwards deliver
#                         must raise SolidLoop::McpError
RSpec.shared_examples "a solid_loop mcp transport" do
  let(:tool_arguments) { {} }
  let(:stateless_transport) { false }
  let(:transport_failure) { nil }

  def build_envelope(method, params = {})
    { jsonrpc: "2.0", id: SecureRandom.uuid, method: method, params: params }
  end

  def initialize_envelope
    build_envelope("initialize", {
      protocolVersion: "2024-11-05",
      capabilities:    {},
      clientInfo:      { name: "solid_loop", version: SolidLoop::VERSION }
    })
  end

  def init_session_id
    transport.deliver(initialize_envelope).session_id
  end

  describe "initialize" do
    it "returns a successful Result with coherent session identity" do
      result = transport.deliver(initialize_envelope)

      expect(result).to be_a(SolidLoop::Mcp::Result)
      expect(200..299).to cover(result.status)
      if stateless_transport
        expect(result.session_id).to be_nil
      else
        expect(result.session_id).to be_a(String)
      end
    end
  end

  describe "wire logs" do
    it "records the exact raw request and a raw response on every Result" do
      payload = initialize_envelope
      result  = transport.deliver(payload)

      expect(result.raw_request).to eq(payload)
      expect(result.raw_response).to be_present
    end
  end

  describe "tools/list" do
    it "returns a JSON-RPC envelope with a tools array" do
      result = transport.deliver(build_envelope("tools/list"), session_id: init_session_id)

      expect(200..299).to cover(result.status)
      expect(result.body.dig("result", "tools")).to be_an(Array)
    end
  end

  describe "session round-trip" do
    it "accepts the session id returned by initialize on subsequent calls" do
      payload = build_envelope("tools/call", { name: known_tool_name, arguments: tool_arguments })
      result  = transport.deliver(payload, session_id: init_session_id)

      expect(200..299).to cover(result.status)
      expect(result.body["error"]).to be_nil
    end
  end

  describe "protocol-level failures" do
    it "surfaces them in the Result instead of raising" do
      result = transport.deliver(build_envelope("bogus/method"), session_id: init_session_id)

      failed_status = !(200..299).cover?(result.status)
      error_body    = result.body.is_a?(Hash) && result.body["error"].present?
      expect(failed_status || error_body).to be(true)
    end
  end

  describe "transport-level failures" do
    it "raises SolidLoop::McpError" do
      skip "no transport_failure hook provided" unless transport_failure

      session_id = init_session_id
      failing    = transport_failure.call || transport

      expect {
        failing.deliver(build_envelope("tools/list"), session_id: session_id)
      }.to raise_error(SolidLoop::McpError)
    end
  end

  describe "thread safety" do
    it "handles concurrent deliver calls on a shared instance" do
      session_id = init_session_id

      results = Array.new(8) {
        Thread.new { transport.deliver(build_envelope("tools/list"), session_id: session_id) }
      }.map(&:value)

      expect(results).to all(be_a(SolidLoop::Mcp::Result))
      results.each { |r| expect(200..299).to cover(r.status) }
    end
  end
end
