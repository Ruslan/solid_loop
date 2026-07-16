FactoryBot.define do
  factory :solid_loop_loop, class: "SolidLoop::Loop" do
    agent_class_name { "TestAgent" }
    status           { "init" }
    state            { {} }

    # DB invariant `running_requires_token`: a `running` loop must carry an
    # execution_token (the token IS the generation fence / LLM lease). Stamp one
    # by default when a spec builds a running loop without specifying it, so
    # existing setups stay valid without repeating the token everywhere.
    after(:build) do |loop_record|
      if loop_record.status == "running" && loop_record.execution_token.blank?
        loop_record.execution_token = SecureRandom.uuid
      end
    end
  end
end
