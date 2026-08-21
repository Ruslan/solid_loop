module SolidLoop
  class McpSessionsController < ApplicationController
    before_action :set_session, only: %i[show inspector run_tool]

    def index
      @pagination = paginate(SolidLoop::Admin::McpSessionsQuery.new(params).call)
      @mcp_sessions = @pagination[:records]

      # A session is only ever reused while its loop can still run, so "is this
      # session still usable" is really "is its loop still alive" — plus whether
      # tool discovery ever produced anything. Both are gathered in one grouped
      # query each instead of touching `session.loop` / `session.mcp_tools` per
      # row (an N+1 over two tables on every page view).
      session_ids = @mcp_sessions.map(&:id)
      @loop_statuses = SolidLoop::Loop
        .where(id: @mcp_sessions.map(&:loop_id).compact.uniq)
        .pluck(:id, :status)
        .to_h
      @tool_counts = SolidLoop::McpTool.where(mcp_session_id: session_ids).group(:mcp_session_id).count
    end

    def show
      @mcp_tools = @mcp_session.mcp_tools.order(:name)
      @recent_tool_calls = SolidLoop::ToolCall.where(mcp_session_id: @mcp_session.id).order(created_at: :desc).limit(20)
    end

    def inspector
      @tools = @mcp_session.mcp_tools.order(:name)
      @selected_tool = params[:tool_name].present? ? @tools.find_by(name: params[:tool_name]) : @tools.first

      if params[:replay_tool_call_id].present?
        tc = SolidLoop::ToolCall.find(params[:replay_tool_call_id])
        @replay_arguments = tc.arguments
        @selected_tool = @tools.find_by(name: tc.function_name) || @selected_tool
      end
    end

    def run_tool
      tool_name = params[:tool_name]
      arguments = params[:arguments]&.to_unsafe_h || {}

      @tools = @mcp_session.mcp_tools.order(:name)
      @tool = @mcp_session.mcp_tools.find_by!(name: tool_name)
      @selected_tool = @tool
      agent = @mcp_session.loop&.agent

      start_time = Time.current
      result_hash = @tool.call(agent: agent, arguments: arguments)
      duration = Time.current - start_time

      @result = result_hash[:result]
      @is_error = !result_hash[:success]
      @duration = result_hash[:duration] || duration
      @log = result_hash[:log]

      respond_to do |format|
        format.turbo_stream do
          content = render_to_string(
            partial: "solid_loop/mcp_sessions/tool_output",
            formats: [ :html ],
            locals: { result: @result, is_error: @is_error, duration: @duration, log: @log }
          )

          render html: <<~HTML.html_safe, content_type: "text/vnd.turbo-stream.html"
            <turbo-stream action="update" target="sl-inspector-output">
              <template>#{content}</template>
            </turbo-stream>
          HTML
        end
        format.html { render :inspector }
      end
    end

    private

    def set_session
      @mcp_session = SolidLoop::McpSession.find(params[:id])
    end
  end
end
