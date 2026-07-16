FactoryBot.define do
  factory :solid_loop_message, class: "SolidLoop::Message" do
    association :loop, factory: :solid_loop_loop
    role    { "user" }
    status  { "pending" }
    content { "Test message" }
  end
end
