require "rails_helper"

RSpec.describe SolidLoop::Mcp::StdioTransport do
  let(:server_script) { File.join(GEM_ROOT, "spec/fixtures/stdio_mcp_server.rb") }
  let(:base_command) { [ RbConfig.ruby, server_script ] }

  subject(:transport) { described_class.new(command: base_command, timeout: 15) }

  def build_envelope(method, params = {})
    { jsonrpc: "2.0", id: SecureRandom.uuid, method: method, params: params }
  end

  it_behaves_like "a solid_loop mcp transport" do
    let(:transport) { described_class.new(command: base_command, timeout: 15) }
    let(:known_tool_name) { "echo" }
    let(:tool_arguments) { { text: "hi" } }
    let(:stateless_transport) { true }
    let(:transport_failure) do
      -> { described_class.new(command: base_command + [ "--hang" ], timeout: 0.4) }
    end
  end

  describe "argv-only command" do
    it "rejects a shell string" do
      expect {
        described_class.new(command: "ruby #{server_script}")
      }.to raise_error(ArgumentError, /argv Array/)
    end

    it "rejects an empty array" do
      expect { described_class.new(command: []) }.to raise_error(ArgumentError, /argv Array/)
    end
  end

  describe "#deliver" do
    it "answers initialize directly and stays stateless" do
      result = transport.deliver(build_envelope("initialize", { protocolVersion: "2024-11-05" }))

      expect(result.session_id).to be_nil
      expect(result.status).to eq(200)
      expect(result.body.dig("result", "serverInfo", "name")).to eq("stdio-fixture")
    end

    it "performs its own handshake before a tool call and returns the tool result" do
      payload = build_envelope("tools/call", { name: "echo", arguments: { text: "spawned" } })
      result  = transport.deliver(payload, session_id: "synthetic-1")

      expect(result.body.dig("result", "content", 0, "text")).to eq("spawned")
      expect(result.raw_request).to eq(payload)
    end

    it "captures stderr into the Result for the wire log" do
      result = transport.deliver(build_envelope("tools/list"))

      expect(result.stderr).to include("handling initialize")
      expect(result.stderr).to include("handling tools/list")
    end

    it "keeps non-protocol stdout lines (plain text and non-Hash JSON) as diagnostics instead of failing" do
      chatty = described_class.new(command: base_command + [ "--chatty" ], timeout: 15)

      result = chatty.deliver(build_envelope("tools/list"))

      expect(result.body.dig("result", "tools")).to be_an(Array)
      expect(result.stderr).to include("[stdout] starting up...")
      expect(result.stderr).to include("[stdout] 42")
    end

    it "honors the per-call timeout when the server never drains stdin" do
      deaf = described_class.new(command: base_command + [ "--deaf" ], timeout: 0.5)
      huge = build_envelope("initialize", { blob: "x" * 1_000_000 })

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect { deaf.deliver(huge) }.to raise_error(SolidLoop::McpError, /timed out after 0.5s/)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 5
    end

    it "passes env: and cwd: to the child process" do
      probing = described_class.new(
        command: base_command,
        env:     { "STDIO_PROBE" => "42" },
        cwd:     File.dirname(server_script),
        timeout: 15
      )

      result = probing.deliver(build_envelope("tools/call", { name: "probe", arguments: {} }))
      text   = result.body.dig("result", "content", 0, "text")

      expect(text.split("|").first).to eq("42")
      expect(text.split("|").last).to end_with("spec/fixtures")
    end

    it "raises McpError when the binary cannot be spawned" do
      broken = described_class.new(command: [ "definitely-not-a-real-binary-xyz" ], timeout: 5)

      expect {
        broken.deliver(build_envelope("tools/list"))
      }.to raise_error(SolidLoop::McpError, /failed to spawn/)
    end

    it "raises McpError when the server exits before responding" do
      dying = described_class.new(command: base_command + [ "--exit" ], timeout: 5)

      expect {
        dying.deliver(build_envelope("tools/list"))
      }.to raise_error(SolidLoop::McpError, /exited before responding|closed its stdin/)
    end

    it "kills a hanging server after the per-call timeout" do
      hanging = described_class.new(command: base_command + [ "--hang" ], timeout: 0.4)

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect {
        hanging.deliver(build_envelope("tools/list"))
      }.to raise_error(SolidLoop::McpError, /timed out after 0.4s/)

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 5
    end

    it "includes stderr in transport error messages" do
      hanging = described_class.new(command: base_command + [ "--hang" ], timeout: 0.4)

      expect {
        hanging.deliver(build_envelope("tools/list"))
      }.to raise_error(SolidLoop::McpError, /stderr:/)
    end
  end
end
