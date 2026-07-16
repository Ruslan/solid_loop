require "rails_helper"

RSpec.describe SolidLoop::Mcp::ClientFactory do
  let(:toolset_class) do
    Class.new(SolidLoop::Mcp::Toolset) do
      server_name "search"

      tool "verify", description: "Verify", input_schema: { type: "object" } do |_a, _c|
        "ok"
      end
    end
  end

  describe ".transport_for" do
    it "builds an HttpTransport from the url form" do
      transport = described_class.transport_for(name: :main, url: "http://mcp.local")
      expect(transport).to be_a(SolidLoop::Mcp::HttpTransport)
    end

    it "instantiates a toolset class" do
      transport = described_class.transport_for(name: :search, toolset: toolset_class)
      expect(transport).to be_a(toolset_class)
    end

    it "passes a toolset instance through unchanged" do
      instance = toolset_class.new
      expect(described_class.transport_for(name: :search, toolset: instance)).to be(instance)
    end

    it "passes an explicit transport through unchanged" do
      custom = Object.new
      expect(described_class.transport_for(name: :fs, transport: custom)).to be(custom)
    end

    it "raises when no transport source is configured" do
      expect {
        described_class.transport_for(name: :broken)
      }.to raise_error(SolidLoop::McpError, /must provide url:, toolset:, or transport:/)
    end
  end

  describe ".transport_kind" do
    it "classifies the entry forms" do
      stdio = SolidLoop::Mcp::StdioTransport.new(command: %w[echo-server])

      expect(described_class.transport_kind(url: "http://x")).to eq("http")
      expect(described_class.transport_kind(toolset: toolset_class)).to eq("local")
      expect(described_class.transport_kind(transport: stdio)).to eq("stdio")
      expect(described_class.transport_kind(transport: Object.new)).to eq("custom")
    end
  end

  describe ".client_for" do
    it "returns a client wired to the resolved transport" do
      client = described_class.client_for({ name: :search, toolset: toolset_class })
      expect(client).to be_a(SolidLoop::McpClient)
      expect(client.transport).to be_a(toolset_class)
    end

    it "treats non-http transports as stateless: initialize synthesizes a session id" do
      client = described_class.client_for({ name: :search, toolset: toolset_class })
      expect(client.initialize_session).to be_a(String)
    end

    it "respects an explicit stateless: false override" do
      client = described_class.client_for({ name: :search, toolset: toolset_class, stateless: false })
      expect { client.initialize_session }.to raise_error(SolidLoop::McpError)
    end

    it "validates session_recovery eagerly at construction" do
      expect {
        described_class.client_for({ name: :search, toolset: toolset_class, session_recovery: :retry_forever })
      }.to raise_error(SolidLoop::McpError, /Invalid session_recovery :retry_forever/)

      expect {
        described_class.client_for({ name: :search, toolset: toolset_class, session_recovery: :fail })
      }.not_to raise_error
    end
  end
end
