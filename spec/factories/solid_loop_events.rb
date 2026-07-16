FactoryBot.define do
  factory :solid_loop_event, class: "SolidLoop::Event" do
    association :loop, factory: :solid_loop_loop
    association :eventable, factory: :solid_loop_message
    name        { "llm_completion" }
    http_method { "POST" }
    headers       { {} }
    request_data  { {} }
    response_data { {} }
  end
end
