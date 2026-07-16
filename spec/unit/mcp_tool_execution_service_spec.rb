require "rails_helper"

RSpec.describe SolidLoop::McpToolExecutionService do
  let(:loop_record) { create(:solid_loop_loop, agent_class_name: "TestAgent") }
  let(:agent) { loop_record.agent }
  let(:mcp_session) { create(:solid_loop_mcp_session, loop: loop_record, mcp_name: mcp_name, session_id: "sess-1") }
  let(:mcp_tool) { create(:solid_loop_mcp_tool, mcp_session: mcp_session, name: "list_files") }
  let(:mcp_name) { "main" } # matches TestAgent#mcps config name

  let(:client) do
    instance_double(SolidLoop::McpClient, last_result: nil, wire_log: "wire log")
  end

  before do
    allow(SolidLoop::McpClient).to receive(:new).and_return(client)
    allow(client).to receive(:last_tool_error?).and_return(false)
  end

  describe ".call" do
    it "delegates to a new instance and returns a success result" do
      allow(client).to receive(:call_tool).and_return("files listed")

      result = described_class.call(mcp_tool: mcp_tool, agent: agent, arguments: { "path" => "/" })

      expect(result[:success]).to be(true)
      expect(result[:result]).to eq("files listed")
      expect(result[:duration]).to be_a(Numeric)
      expect(result[:retries_count]).to eq(0)
    end
  end

  describe "#call" do
    subject(:service) { described_class.new(mcp_tool, agent) }

    it "invokes the tool via the client using the session id" do
      expect(client).to receive(:call_tool).with("sess-1", "list_files", { "path" => "/" }, meta: nil).and_return("ok")
      result = service.call({ "path" => "/" })
      expect(result[:success]).to be(true)
      expect(result[:result]).to eq("ok")
    end

    it "sends the tool call's idempotency key as MCP _meta" do
      loop_message = create(:solid_loop_message, loop: loop_record, role: "assistant")
      tool_call = create(:solid_loop_tool_call, message: loop_message, function_name: "list_files")
      service = described_class.new(mcp_tool, agent, tool_call: tool_call)

      expect(client).to receive(:call_tool)
        .with("sess-1", "list_files", {}, meta: { "solidloop/idempotencyKey" => tool_call.idempotency_key })
        .and_return("ok")

      expect(service.call({})[:success]).to be(true)
    end

    it "records an MCP isError result as unsuccessful without raising" do
      allow(client).to receive(:call_tool).and_return("handler failed")
      allow(client).to receive(:last_tool_error?).and_return(true)

      result = service.call({})

      expect(result[:success]).to be(false)
      expect(result[:result]).to eq("handler failed")
    end

    context "when the MCP configuration is missing" do
      let(:mcp_name) { "not-configured" }

      it "returns a graceful McpError result without calling the tool" do
        expect(client).not_to receive(:call_tool)
        result = service.call({})
        expect(result[:success]).to be(false)
        expect(result[:result]).to include("MCP configuration or session")
      end
    end

    context "when the session becomes invalid" do
      it "recovers the session and retries once" do
        call_count = 0
        allow(client).to receive(:call_tool) do
          call_count += 1
          raise SolidLoop::McpSessionInvalidError, "invalid" if call_count == 1
          "recovered result"
        end
        allow(client).to receive(:initialize_session).and_return("sess-2")

        result = service.call({})

        expect(result[:success]).to be(true)
        expect(result[:result]).to eq("recovered result")
        expect(result[:retries_count]).to eq(1)
        expect(mcp_session.reload.session_id).to eq("sess-2")
      end

      it "gives up after a second invalid session and returns an error result" do
        allow(client).to receive(:call_tool).and_raise(SolidLoop::McpSessionInvalidError, "still invalid")
        allow(client).to receive(:initialize_session).and_return("sess-2")

        result = service.call({})

        expect(result[:success]).to be(false)
        expect(result[:result]).to include("still invalid")
      end
    end

    context "when session_recovery is :fail" do
      before do
        allow(agent).to receive(:mcps).and_return(
          [ { name: "main", url: "http://mcp.local", session_recovery: :fail } ]
        )
      end

      it "does not re-initialize the session and fails the tool call loudly" do
        allow(client).to receive(:call_tool).and_raise(SolidLoop::McpSessionInvalidError, "invalid")
        expect(client).not_to receive(:initialize_session)

        result = service.call({})

        expect(result[:success]).to be(false)
        expect(result[:result]).to include("session_recovery is :fail")
        expect(result[:retries_count]).to eq(0)
        expect(mcp_session.reload.session_id).to eq("sess-1")
      end
    end

    context "when session_recovery is invalid" do
      before do
        allow(agent).to receive(:mcps).and_return(
          [ { name: "main", url: "http://mcp.local", session_recovery: :retry_forever } ]
        )
      end

      it "returns a config error result" do
        allow(client).to receive(:call_tool).and_raise(SolidLoop::McpSessionInvalidError, "invalid")

        result = service.call({})

        expect(result[:success]).to be(false)
        expect(result[:result]).to include("Invalid session_recovery")
      end
    end

    context "when the client raises a non-MCP exception" do
      it "wraps it in an error result with an Exception prefix" do
        allow(client).to receive(:call_tool).and_raise(RuntimeError, "network boom")
        result = service.call({})
        expect(result[:success]).to be(false)
        expect(result[:result]).to eq("Exception: network boom")
        expect(result[:response_data]).to include(error: "network boom")
      end
    end

    context "with a toolset transport (in-process)" do
      let(:mcp_name) { "search" }
      let(:mcp_tool) { create(:solid_loop_mcp_tool, mcp_session: mcp_session, name: "search__verify") }

      let(:search_tools) do
        Class.new(SolidLoop::Mcp::Toolset) do
          server_name "search"

          tool "verify", description: "Verify", input_schema: { type: "object" } do |args, ctx|
            { "loop_id" => ctx.loop.id, "echo" => args["value"] }
          end
        end
      end

      before do
        allow(SolidLoop::McpClient).to receive(:new).and_call_original
        allow(agent).to receive(:mcps).and_return(
          [ { name: :search, toolset: search_tools, prefix: "search" } ]
        )
      end

      it "executes the tool in-process with the call context and the prefix stripped" do
        result = service.call({ "value" => "hi" })

        expect(result[:success]).to be(true)

        parsed = JSON.parse(result[:result])
        expect(parsed).to eq("loop_id" => loop_record.id, "echo" => "hi")

        expect(result[:request_data][:method]).to eq("tools/call")
        expect(result[:request_data].dig(:params, :name)).to eq("verify")
        expect(result[:response_data].dig("result", "structuredContent", "echo")).to eq("hi")
        expect(result[:log]).to include("tools/call")
      end

      it "exposes the tool call's idempotency key to the in-process handler" do
        search_tools.tool "idem", description: "Idempotency", input_schema: { type: "object" } do |_args, ctx|
          ctx.idempotency_key
        end
        mcp_tool.update!(name: "search__idem")
        assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
        tool_call = create(:solid_loop_tool_call, message: assistant, function_name: "search__idem")

        result = described_class.new(mcp_tool, agent, tool_call: tool_call).call({})

        expect(result[:result]).to eq("solid_loop:tool_call:#{tool_call.id}")
        expect(result[:request_data].dig(:params, :_meta)).to eq(
          "solidloop/idempotencyKey" => tool_call.idempotency_key
        )
      end

      it "passes the agent principal to the in-process handler" do
        allow(agent).to receive(:mcp_principal).and_return("actor-123")
        search_tools.tool "principal", description: "Principal", input_schema: { type: "object" } do |_args, ctx|
          ctx.principal
        end
        mcp_tool.update!(name: "search__principal")

        result = service.call({})

        expect(result[:result]).to eq("actor-123")
      end
    end
  end
end
