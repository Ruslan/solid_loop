FactoryBot.define do
  factory :solid_loop_mcp_session, class: "SolidLoop::McpSession" do
    association :loop, factory: :solid_loop_loop
    sequence(:mcp_name)   { |n| "mcp_#{n}" }
    sequence(:session_id) { |n| "session-#{n}" }
    metadata { {} }
  end
end
