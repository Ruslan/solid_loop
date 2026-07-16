FactoryBot.define do
  factory :solid_loop_mcp_tool, class: "SolidLoop::McpTool" do
    association :mcp_session, factory: :solid_loop_mcp_session
    sequence(:name) { |n| "tool_#{n}" }
    description  { "A tool" }
    input_schema { {} }
  end
end
