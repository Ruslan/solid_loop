module SolidLoop
  class ToolCallsController < ApplicationController
    def index
      @pagination = paginate(SolidLoop::Admin::ToolCallsQuery.new(params).call)
      @tool_calls = @pagination[:records]
      @loop_ids_by_message = loop_ids_by_message(@tool_calls)
      @function_names = function_filter_options
    end

    def show
      @tool_call = SolidLoop::ToolCall.find(params[:id])
    end

    private

    # The loop a tool call belongs to lives one hop away (tool_call -> message ->
    # loop_id). Reading it as `tool_call.message.loop_id` in the view is an N+1
    # over a table that grows by several rows per turn, and `includes(:message)`
    # would drag every message's content / reasoning_content / tool_calls_raw
    # (routinely tens of KB each) into memory to read a single bigint. One narrow
    # pluck keyed by message_id instead: a single extra query, two columns.
    def loop_ids_by_message(tool_calls)
      message_ids = tool_calls.map(&:message_id).compact.uniq
      return {} if message_ids.empty?

      SolidLoop::Message.where(id: message_ids).pluck(:id, :loop_id).to_h
    end

    # The callable functions are a small, known set — the tools discovered from
    # the MCP servers — so the filter is a select, not a free-text box the user
    # has to spell from memory. `solid_loop_mcp_tools` is bounded by
    # (sessions x tools) and is the cheap side of this lookup; DISTINCTing the
    # ever-growing tool_calls table would not be.
    def function_filter_options
      names = SolidLoop::McpTool.distinct.order(:name).pluck(:name)

      # Keep a hand-entered / bookmarked filter selectable even when its tool is
      # no longer advertised by any session, so the URL is never silently
      # rewritten to "All".
      current = params[:function_name].presence
      current ? (names + [ current ]).uniq : names
    end
  end
end
