require "rails_helper"

RSpec.describe "SolidLoop admin inbound MCP sessions", type: :request do
  let!(:search_session) do
    create(:solid_loop_mcp_inbound_session, server_name: "search",
           session_id: "search-sid", principal: "client-7")
  end
  let!(:weather_session) do
    create(:solid_loop_mcp_inbound_session, server_name: "weather",
           session_id: "weather-sid", principal: "auditor", terminated_at: Time.current)
  end

  describe "GET index" do
    it "lists sessions with server, principal and status" do
      get "/solid_loop/mcp_inbound_sessions"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("search-sid", "weather-sid", "client-7", "auditor")
      expect(response.body).to include("ACTIVE", "TERMINATED")
    end

    it "filters by server_name" do
      get "/solid_loop/mcp_inbound_sessions?server_name=search"

      expect(response.body).to include("search-sid")
      expect(response.body).not_to include("weather-sid")
    end
  end

  describe "GET show" do
    it "renders session details and its events" do
      create(:solid_loop_event, loop: nil, eventable: search_session,
             name: "mcp_inbound_tools_call")

      get "/solid_loop/mcp_inbound_sessions/#{search_session.id}"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("search", "client-7", "mcp_inbound_tools_call")
    end
  end
end
