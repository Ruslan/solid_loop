module SolidLoop
  class McpToolsController < ApplicationController
    def index
      @pagination = paginate(SolidLoop::Admin::McpToolsQuery.new(params).call)
      @mcp_tools = @pagination[:records]
    end

    def show
      @mcp_tool = SolidLoop::McpTool.find(params[:id])
      @recent_tool_calls = SolidLoop::ToolCall
        .where(mcp_session_id: @mcp_tool.mcp_session_id, function_name: @mcp_tool.name)
        .order(created_at: :desc)
        .limit(20)
    end
  end
end
