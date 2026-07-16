module SolidLoop
  class McpInboundSessionsController < ApplicationController
    def index
      @pagination = paginate(SolidLoop::Admin::McpInboundSessionsQuery.new(params).call)
      @mcp_inbound_sessions = @pagination[:records]
    end

    def show
      @mcp_inbound_session = SolidLoop::McpInboundSession.find(params[:id])
      @recent_events = @mcp_inbound_session.events.order(created_at: :desc).limit(20)
    end
  end
end
