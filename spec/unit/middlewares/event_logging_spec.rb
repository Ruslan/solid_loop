require "rails_helper"

RSpec.describe SolidLoop::Middlewares::EventLogging do
  it "redacts provider credentials from persisted URLs and wire logs" do
    message = create(:solid_loop_message)
    env = SolidLoop::Pipeline::Context.new(loop_id: message.loop_id)
    env.agent = instance_double(TestAgent, streaming?: false)
    env.model_config = { base_url: "https://llm.example", api_token: "openai-secret" }
    env.payload = { messages: [] }
    env.triggering_message = message

    inner_app = lambda do |context|
      context.request_url = "https://llm.example/generate?key=gemini-secret&alt=json"
      context.log_buffer.write("Authorization: Bearer openai-secret\nx-api-key: anthropic-secret\n")
      context.debug_output.write("api-key: debug-secret\n")
      context.exception = StandardError.new("request failed at https://llm.example?api_key=error-secret")
      context.response = Struct.new(:body).new("{}")
    end

    described_class.new(inner_app).call(env)

    event = env.event.reload
    expect(event.url).to eq("https://llm.example/generate?key=[REDACTED]&alt=json")
    expect(event.log).to include(
      "Authorization: [REDACTED]",
      "x-api-key: [REDACTED]",
      "api-key: [REDACTED]"
    )
    expect(event.response_data["error"]).to include("api_key=[REDACTED]")
    expect(event.url + event.log + event.response_data["error"]).not_to match(
      /gemini-secret|anthropic-secret|openai-secret|debug-secret|error-secret/
    )
  end
end
