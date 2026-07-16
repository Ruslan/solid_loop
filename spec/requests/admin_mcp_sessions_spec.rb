require "rails_helper"

RSpec.describe "SolidLoop admin MCP session inspector", type: :request do
  let(:loop_record) { create(:solid_loop_loop, agent_class_name: "TestAgent") }
  let(:mcp_session) { create(:solid_loop_mcp_session, loop: loop_record, mcp_name: "main") }

  let!(:alpha_tool) do
    create(:solid_loop_mcp_tool, mcp_session: mcp_session, name: "a_tool",
           input_schema: { "properties" => { "alpha_field" => { "type" => "string" } } })
  end
  let!(:zeta_tool) do
    create(:solid_loop_mcp_tool, mcp_session: mcp_session, name: "z_tool",
           input_schema: { "properties" => { "zeta_field" => { "type" => "string" } } })
  end

  describe "GET inspector" do
    it "defaults the selection to the first tool by name" do
      get "/solid_loop/mcp_sessions/#{mcp_session.id}/inspector"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("alpha_field")
      expect(response.body).not_to include("zeta_field")
    end

    it "selects the tool named by tool_name" do
      get "/solid_loop/mcp_sessions/#{mcp_session.id}/inspector?tool_name=z_tool"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("zeta_field")
      expect(response.body).not_to include("alpha_field")
    end

    it "prefills arguments and selects the tool from a replayed tool call" do
      message = create(:solid_loop_message, loop: loop_record, role: "assistant")
      tool_call = create(:solid_loop_tool_call, message: message, function_name: "z_tool",
                         arguments: { "zeta_field" => "replayed-value" })

      get "/solid_loop/mcp_sessions/#{mcp_session.id}/inspector?replay_tool_call_id=#{tool_call.id}"

      expect(response).to have_http_status(:ok)
      # z_tool selected because it matches the replayed call's function name
      expect(response.body).to include("zeta_field")
      # replay arguments prefill the form field
      expect(response.body).to include("replayed-value")
    end
  end

  describe "POST run_tool" do
    it "renders the error output (is_error) when the tool execution fails" do
      # The session's mcp_name matches TestAgent's :main config, but no live MCP
      # server is stubbed here, so validation still succeeds and the call fails
      # at the transport layer producing an error result.
      allow_any_instance_of(SolidLoop::McpTool).to receive(:call).and_return(
        success: false,
        result: "Error: MCP tool blew up",
        duration: 0.01,
        log: "wire log here"
      )

      post "/solid_loop/mcp_sessions/#{mcp_session.id}/run_tool.turbo_stream",
           params: { tool_name: "a_tool", arguments: { alpha_field: "x" } },
           headers: { "Accept" => "text/vnd.turbo-stream.html" }

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("turbo-stream")
      expect(response.body).to include("Error: MCP tool blew up")
      expect(response.body).to include("var(--sl-error)")
      expect(response.body).to include("wire log here")
    end

    it "renders successful output through the turbo_stream response" do
      allow_any_instance_of(SolidLoop::McpTool).to receive(:call).and_return(
        success: true,
        result: "tool succeeded output",
        duration: 0.5,
        log: nil
      )

      post "/solid_loop/mcp_sessions/#{mcp_session.id}/run_tool.turbo_stream",
           params: { tool_name: "a_tool", arguments: {} },
           headers: { "Accept" => "text/vnd.turbo-stream.html" }

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("turbo-stream")
      expect(response.body).to include("tool succeeded output")
      expect(response.body).to include("var(--sl-text-color)")
      expect(response.body).to include("Duration:")
    end

    it "passes the request arguments through to the tool call" do
      captured = nil
      allow_any_instance_of(SolidLoop::McpTool).to receive(:call) do |_tool, agent:, arguments:|
        captured = arguments
        { success: true, result: "ok", duration: 0.1, log: nil }
      end

      post "/solid_loop/mcp_sessions/#{mcp_session.id}/run_tool.turbo_stream",
           params: { tool_name: "a_tool", arguments: { alpha_field: "hello" } },
           headers: { "Accept" => "text/vnd.turbo-stream.html" }

      expect(captured).to eq("alpha_field" => "hello")
    end
  end
end
