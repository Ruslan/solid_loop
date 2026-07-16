FactoryBot.define do
  factory :solid_loop_tool_call, class: "SolidLoop::ToolCall" do
    association :message, factory: :solid_loop_message
    sequence(:function_name) { |n| "function_#{n}" }
    sequence(:tool_call_id)  { |n| "call-#{n}" }
    arguments { {} }
    is_success { true }
  end
end
