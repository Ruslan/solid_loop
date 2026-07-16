require "rails_helper"

RSpec.describe SolidLoop::Admin::McpInboundSessionsQuery do
  let!(:search) do
    create(:solid_loop_mcp_inbound_session, server_name: "search",
           session_id: "abc-123", principal: "client-7", created_at: 1.hour.ago)
  end
  let!(:weather) do
    create(:solid_loop_mcp_inbound_session, server_name: "weather",
           session_id: "xyz-789", principal: "auditor")
  end

  it "returns all sessions newest-first without filters" do
    expect(described_class.new({}).call).to eq([ weather, search ])
  end

  it "filters by exact server_name" do
    expect(described_class.new({ server_name: "search" }).call).to eq([ search ])
  end

  it "filters by session_id substring" do
    expect(described_class.new({ session_id: "yz-7" }).call).to eq([ weather ])
  end

  it "filters by principal substring" do
    expect(described_class.new({ principal: "client" }).call).to eq([ search ])
  end

  it "ignores blank params" do
    expect(described_class.new({ server_name: " " }).call).to match_array([ search, weather ])
  end
end
