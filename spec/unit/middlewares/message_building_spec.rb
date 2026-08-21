require "rails_helper"

RSpec.describe SolidLoop::Middlewares::MessageBuilding do
  # A no-op inner app: the payload is fully built on the way DOWN, so the
  # assertions read env.payload after the middleware returns.
  let(:inner_app) { ->(_env) { } }

  def context_for(loop_record)
    SolidLoop::Pipeline::Context.new(loop_id: loop_record.id).tap do |env|
      env.model_config = { model: "test-model" }
    end
  end

  def agent_double(llm_params: {}, max_tokens: nil, reasoning_effort: nil)
    instance_double(TestAgent, streaming?: false, llm_params: llm_params,
                               max_tokens: max_tokens, reasoning_effort: reasoning_effort)
  end

  def loop_with_message
    create(:solid_loop_loop).tap do |loop_record|
      create(:solid_loop_message, loop: loop_record, role: "user", content: "hi")
    end
  end

  it "builds the base payload when the agent supplies no extra params" do
    loop_record = create(:solid_loop_loop)
    create(:solid_loop_message, loop: loop_record, role: "user", content: "hi")

    env = context_for(loop_record)
    env.agent = agent_double(llm_params: {})

    described_class.new(inner_app).call(env)

    expect(env.payload).to eq(
      model: "test-model",
      messages: [ { role: "user", content: "hi" } ],
      stream: false
    )
  end

  it "merges llm_params over the built payload" do
    loop_record = create(:solid_loop_loop)
    create(:solid_loop_message, loop: loop_record, role: "user", content: "hi")

    env = context_for(loop_record)
    env.agent = agent_double(llm_params: { reasoning_effort: "low", temperature: 0.2 })

    described_class.new(inner_app).call(env)

    expect(env.payload[:reasoning_effort]).to eq("low")
    expect(env.payload[:temperature]).to eq(0.2)
    # the gem's own keys survive the merge
    expect(env.payload[:model]).to eq("test-model")
    expect(env.payload[:messages].size).to eq(1)
  end

  it "lets the host override a key the gem set" do
    loop_record = create(:solid_loop_loop)
    create(:solid_loop_message, loop: loop_record, role: "user", content: "hi")

    env = context_for(loop_record)
    env.agent = agent_double(llm_params: { stream: true })

    described_class.new(inner_app).call(env)

    expect(env.payload[:stream]).to be(true)
  end

  it "symbolizes string keys so they cannot duplicate a gem-set key" do
    loop_record = create(:solid_loop_loop)
    create(:solid_loop_message, loop: loop_record, role: "user", content: "hi")

    env = context_for(loop_record)
    env.agent = agent_double(llm_params: { "model" => "override-model", "top_p" => 0.9 })

    described_class.new(inner_app).call(env)

    expect(env.payload[:model]).to eq("override-model")
    expect(env.payload[:top_p]).to eq(0.9)
    expect(env.payload.keys).to all(be_a(Symbol))
  end

  it "deep-merges nested hashes instead of replacing them" do
    loop_record = create(:solid_loop_loop)
    create(:solid_loop_message, loop: loop_record, role: "user", content: "hi")

    env = context_for(loop_record)
    env.agent = agent_double(llm_params: { thinking: { type: "enabled" } })

    described_class.new(inner_app).call(env)

    expect(env.payload[:thinking]).to eq(type: "enabled")
  end
  describe "max_tokens" do
    it "omits the key entirely when the agent leaves max_tokens nil" do
      env = context_for(loop_with_message)
      env.agent = agent_double(max_tokens: nil)

      described_class.new(inner_app).call(env)

      expect(env.payload).not_to have_key(:max_tokens)
    end

    it "sends the key when the agent opts in" do
      env = context_for(loop_with_message)
      env.agent = agent_double(max_tokens: 4096)

      described_class.new(inner_app).call(env)

      expect(env.payload[:max_tokens]).to eq(4096)
    end

    it "lets llm_params override the agent's max_tokens" do
      env = context_for(loop_with_message)
      env.agent = agent_double(max_tokens: 4096, llm_params: { max_tokens: 128 })

      described_class.new(inner_app).call(env)

      expect(env.payload[:max_tokens]).to eq(128)
    end
  end
  describe "reasoning_effort" do
    it "omits the key when the agent leaves it nil" do
      env = context_for(loop_with_message)
      env.agent = agent_double(reasoning_effort: nil)

      described_class.new(inner_app).call(env)

      expect(env.payload).not_to have_key(:reasoning_effort)
    end

    it "sets the canonical key so each dialect can render its own shape" do
      env = context_for(loop_with_message)
      env.agent = agent_double(reasoning_effort: "low")

      described_class.new(inner_app).call(env)

      expect(env.payload[:reasoning_effort]).to eq("low")
    end

    it "lets llm_params override the hook" do
      env = context_for(loop_with_message)
      env.agent = agent_double(reasoning_effort: "low", llm_params: { reasoning_effort: "high" })

      described_class.new(inner_app).call(env)

      expect(env.payload[:reasoning_effort]).to eq("high")
    end
  end

  describe "tool result `name`" do
    # A tool call the model sent with invalid JSON arguments never becomes a
    # ToolCall row — ResponseParsing answers it with a "Tool call rejected"
    # message instead — so the name has to come from the raw payload. Sending
    # `"name": null` instead is a 500 on llama.cpp ("type must be string, but is
    # null"), and because the message stays in history the loop then fails on
    # every retry.
    def build(loop_record)
      env = context_for(loop_record)
      env.agent = agent_double
      described_class.new(inner_app).call(env)
      env.payload[:messages]
    end

    it "resolves the name from tool_calls_raw when no ToolCall row exists" do
      loop_record = create(:solid_loop_loop)
      create(:solid_loop_message, loop: loop_record, role: "user", content: "hi")
      create(:solid_loop_message, loop: loop_record, role: "assistant", content: "",
                                  tool_calls_raw: [ { "id" => "call_x", "type" => "function",
                                                      "function" => { "name" => "fetch_url",
                                                                      "arguments" => "{\"cmd\": tru" } } ])
      create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: "call_x",
                                  content: "Tool call rejected: `fetch_url`")

      tool_msg = build(loop_record).find { |m| m[:role] == "tool" }
      expect(tool_msg[:name]).to eq("fetch_url")
    end

    it "omits the key entirely rather than sending a null name" do
      loop_record = create(:solid_loop_loop)
      create(:solid_loop_message, loop: loop_record, role: "user", content: "hi")
      create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: "orphan",
                                  content: "result")

      tool_msg = build(loop_record).find { |m| m[:role] == "tool" }
      expect(tool_msg).not_to have_key(:name)
      expect(tool_msg[:tool_call_id]).to eq("orphan")
    end
  end
end
