require "rails_helper"

RSpec.describe SolidLoop::McpSessionInitializer do
  let(:loop_record) { create(:solid_loop_loop, agent_class_name: "TestAgent") }
  let(:agent) { loop_record.agent }

  let(:search_tools) do
    Class.new(SolidLoop::Mcp::Toolset) do
      server_name "search"

      tool "verify", description: "Verify rows", input_schema: { type: "object" } do |_a, _c|
        "ok"
      end

      tool "post", description: "Post a row", input_schema: { type: "object" } do |_a, _c|
        "ok"
      end
    end
  end

  before { allow(agent).to receive(:mcps).and_return(mcps) }

  context "with a toolset entry" do
    let(:mcps) { [ { name: :search, toolset: search_tools } ] }

    it "creates a local-transport session with a synthetic session id" do
      described_class.call(loop_record, agent)

      session = loop_record.mcp_sessions.find_by!(mcp_name: "search")
      expect(session.transport_kind).to eq("local")
      expect(session.session_id).to be_present
    end

    it "syncs the declared tools" do
      described_class.call(loop_record, agent)

      session = loop_record.mcp_sessions.find_by!(mcp_name: "search")
      expect(session.mcp_tools.pluck(:name)).to contain_exactly("verify", "post")
      expect(session.mcp_tools.find_by(name: "verify").input_schema).to eq("type" => "object")
    end

    it "records initialize and list_tools events with an mcp:// url" do
      described_class.call(loop_record, agent)

      events = loop_record.events.order(:id)
      expect(events.pluck(:name)).to eq(%w[mcp_initialize mcp_list_tools])
      expect(events.pluck(:url).uniq).to eq([ "mcp://search" ])
      expect(events.last.request_data["method"]).to eq("tools/list")
      expect(events.last.response_data.dig("result", "tools")).to be_an(Array)
    end
  end

  context "with a toolset that declares prompts" do
    let(:prompted_tools) do
      Class.new(search_tools) do
        server_name "search"

        prompt "audit", description: "Audit skeleton" do |_args, _ctx|
          "Audit the period"
        end
      end
    end
    let(:mcps) { [ { name: :search, toolset: prompted_tools } ] }

    it "stores capabilities and the discovered prompts in session metadata" do
      described_class.call(loop_record, agent)

      session = loop_record.mcp_sessions.find_by!(mcp_name: "search")
      expect(session.metadata["capabilities"]).to have_key("prompts")
      expect(session.metadata["prompts"].map { |p| p["name"] }).to eq([ "audit" ])
    end

    it "records an mcp_list_prompts event" do
      described_class.call(loop_record, agent)

      expect(loop_record.events.order(:id).pluck(:name))
        .to eq(%w[mcp_initialize mcp_list_tools mcp_list_prompts])
    end

    it "does not fail session init when prompts discovery fails" do
      allow_any_instance_of(SolidLoop::McpClient)
        .to receive(:list_prompts).and_raise(SolidLoop::McpError, "prompts down")

      expect { described_class.call(loop_record, agent) }.not_to raise_error

      session = loop_record.mcp_sessions.find_by!(mcp_name: "search")
      expect(session.mcp_tools.pluck(:name)).to contain_exactly("verify", "post")
      expect(session.metadata).not_to have_key("prompts")
    end
  end

  context "when the entry form changes for an existing session" do
    let(:mcps) { [ { name: :search, toolset: search_tools } ] }

    it "resyncs transport_kind on refresh" do
      session = create(:solid_loop_mcp_session, loop: loop_record, mcp_name: "search", transport_kind: "http")
      allow(agent).to receive(:refresh_mcp_tools?).and_return(true)

      described_class.call(loop_record, agent)

      expect(session.reload.transport_kind).to eq("local")
    end
  end

  context "when tools/list fails at the transport level" do
    let(:flaky_transport) do
      Class.new do
        include SolidLoop::Mcp::Transport

        def deliver(payload, session_id: nil, context: nil)
          raise SolidLoop::McpError, "boom transport" if payload[:method] == "tools/list"

          SolidLoop::Mcp::Result.new(
            body: { "result" => {} }, session_id: nil,
            raw_request: payload, raw_response: { "result" => {} }, status: 200
          )
        end
      end.new
    end

    let(:mcps) { [ { name: :flaky, transport: flaky_transport } ] }

    it "records the failure event with the exception, not the previous call's envelope" do
      expect {
        described_class.call(loop_record, agent)
      }.to raise_error(SolidLoop::McpError, "boom transport")

      event = loop_record.events.order(:id).last
      expect(event.name).to eq("mcp_list_tools")
      expect(event.response_data).to eq("error" => "boom transport")
      expect(event.request_data).to have_key("session_id")
      expect(event.log).to eq("No response captured")
    end
  end

  context "with a stdio transport entry" do
    let(:stdio_transport) do
      SolidLoop::Mcp::StdioTransport.new(
        command: [ RbConfig.ruby, File.join(GEM_ROOT, "spec/fixtures/stdio_mcp_server.rb") ],
        timeout: 15
      )
    end

    let(:mcps) { [ { name: :fs, transport: stdio_transport } ] }

    it "creates a stdio session and syncs the child process's tools" do
      described_class.call(loop_record, agent)

      session = loop_record.mcp_sessions.find_by!(mcp_name: "fs")
      expect(session.transport_kind).to eq("stdio")
      expect(session.session_id).to be_present
      expect(session.mcp_tools.pluck(:name)).to contain_exactly("echo", "probe")
      expect(loop_record.events.order(:id).last.log).to include("stderr: handling")
    end
  end

  context "with a prefix" do
    let(:mcps) { [ { name: :search, toolset: search_tools, prefix: "search" } ] }

    it "advertises tools under the prefixed name" do
      described_class.call(loop_record, agent)

      session = loop_record.mcp_sessions.find_by!(mcp_name: "search")
      expect(session.mcp_tools.pluck(:name)).to contain_exactly("search__verify", "search__post")
    end

    it "validates whitelisted and required tools by their server-side names" do
      mcps.first[:tools] = %w[verify]

      described_class.call(loop_record, agent)

      session = loop_record.mcp_sessions.find_by!(mcp_name: "search")
      expect(session.mcp_tools.pluck(:name)).to eq(%w[search__verify])
    end
  end

  context "when required tools are missing" do
    let(:mcps) { [ { name: :search, toolset: search_tools, required_tools: %w[nonexistent] } ] }

    it "fails the loop and raises" do
      expect {
        described_class.call(loop_record, agent)
      }.to raise_error(/Required MCP tools missing for search: nonexistent/)

      expect(loop_record.reload.status).to eq("failed")
    end
  end

  context "when tool names collide across servers" do
    let(:other_tools) do
      Class.new(SolidLoop::Mcp::Toolset) do
        server_name "other"

        tool "verify", description: "Also verify", input_schema: { type: "object" } do |_a, _c|
          "ok"
        end
      end
    end

    let(:mcps) do
      [
        { name: :search, toolset: search_tools },
        { name: :other, toolset: other_tools }
      ]
    end

    it "raises at session initialization naming both servers" do
      expect {
        described_class.call(loop_record, agent)
      }.to raise_error(SolidLoop::McpError, /'verify' \(servers: other, search\)/)

      expect(loop_record.reload.status).to eq("failed")
      expect(loop_record.error_message).to include("prefix:")
    end

    it "is resolved by prefixing one of the servers" do
      mcps.last[:prefix] = "other"

      expect { described_class.call(loop_record, agent) }.not_to raise_error
      expect(loop_record.mcp_tools.pluck(:name)).to contain_exactly("verify", "post", "other__verify")
    end
  end
end
