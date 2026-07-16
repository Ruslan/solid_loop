module SolidLoop
  class ToolCallsController < ApplicationController
    def index
      @pagination = paginate(SolidLoop::Admin::ToolCallsQuery.new(params).call)
      @tool_calls = @pagination[:records]
    end

    def show
      @tool_call = SolidLoop::ToolCall.find(params[:id])
    end
  end
end
