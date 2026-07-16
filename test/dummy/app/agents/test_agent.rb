class TestAgent < SolidLoop::Base
  def configure_llm_middlewares(builder)
    return unless loop_record.state.fetch("legacy_xml_tools", false)

    builder.insert_before(
      SolidLoop::Middlewares::ResponseParsing,
      SolidLoop::Middlewares::ToolCallXmlParser
    )
  end

  def llm_provider
    model = loop_record.state["model"] || ENV.fetch("TEST_LLM_MODEL", "test-model")
    {
      base_url:       loop_record.state["base_url"]  || ENV.fetch("TEST_LLM_URL",   "http://llm.local"),
      api_token:      loop_record.state["api_token"] || ENV.fetch("TEST_API_TOKEN",  "test-token"),
      model:          model,
      llm_model_name: model
    }
  end

  def system_prompt
    "You are a test agent."
  end

  def streaming?
    loop_record.state.fetch("streaming", true)
  end

  def sequential_tool_calls?
    loop_record.state.fetch("sequential_tool_calls", false)
  end

  def llm_dialect_name
    (loop_record.state["dialect"] || "open_ai").to_sym
  end

  WORKSPACE_ID = "a1b2c3d4-workspace-uuid"

  def mcps
    [
      {
        name:           :main,
        url:            ENV.fetch("TEST_MCP_URL", "http://mcp.local"),
        api_token:      ENV["TEST_MCP_TOKEN"],
        tools:          %w[list_files read_file write_file shell],
        custom_headers: { "X-Workspace-Id" => WORKSPACE_ID }
      },
      { name: :tasks, toolset: TaskTools }
    ]
  end

  def refresh_mcp_tools?
    loop_record.state.fetch("always_refresh_mcp", false) || loop_record.mcp_tools.empty?
  end
end
