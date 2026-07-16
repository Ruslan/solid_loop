FactoryBot.define do
  factory :solid_loop_mcp_inbound_session, class: "SolidLoop::McpInboundSession" do
    sequence(:server_name) { |n| "server_#{n}" }
    sequence(:session_id)  { |n| "inbound-session-#{n}" }
    principal { "client-1" }
    # Default the identity keys to the label/server_name so factory-built rows
    # mirror what Mcp::Server persists (and the migration's backfill).
    principal_key { principal }
    mount_key     { server_name }
  end
end
