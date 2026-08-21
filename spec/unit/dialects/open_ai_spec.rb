require "rails_helper"

RSpec.describe SolidLoop::Dialects::OpenAi do
  subject(:dialect) { described_class.new }

  describe "#completion_url" do
    it "appends the chat completions path and strips trailing slashes" do
      expect(dialect.completion_url("https://api.openai.com/")).to eq("https://api.openai.com/v1/chat/completions")
    end
  end

  describe "#auth_headers" do
    it "returns a bearer header when a token is present" do
      expect(dialect.auth_headers("secret")).to eq("Authorization" => "Bearer secret")
    end

    it "returns an empty hash when the token is blank" do
      expect(dialect.auth_headers(nil)).to eq({})
    end
  end

  describe "#extract_message_data" do
    it "reads from the message object of the first choice" do
      data = {
        "choices" => [
          { "message" => { "content" => "hello", "tool_calls" => [{ "id" => "1" }] } }
        ]
      }
      res = dialect.extract_message_data(data)
      expect(res[:content]).to eq("hello")
      expect(res[:tool_calls]).to eq([{ "id" => "1" }])
    end

    it "falls back to the delta object for streaming chunks" do
      data = { "choices" => [{ "delta" => { "content" => "chunk" } }] }
      res = dialect.extract_message_data(data)
      expect(res[:content]).to eq("chunk")
      expect(res[:tool_calls]).to eq([])
    end

    it "recognizes each reasoning field variant" do
      %w[reasoning_content reasoning thought].each do |field|
        data = { "choices" => [{ "message" => { field => "why" } }] }
        expect(dialect.extract_message_data(data)[:reasoning]).to eq("why")
      end
    end
  end

  describe "#normalize_response" do
    it "parses an openai usage hash with a positive total" do
      data = {
        "choices" => [{ "message" => { "content" => "hi" } }],
        "usage" => { "prompt_tokens" => 3, "completion_tokens" => 2, "total_tokens" => 5 }
      }
      res = dialect.normalize_response(data)
      expect(res[:usage][:tokens_total]).to eq(5)
      expect(res[:metadata]).to eq({})
    end

    it "falls back to llama timings when usage total is zero" do
      data = {
        "choices" => [{ "message" => { "content" => "hi" } }],
        "usage" => { "total_tokens" => 0 },
        "timings" => { "prompt_n" => 4, "predicted_n" => 6, "predicted_per_second" => 12.0 }
      }
      res = dialect.normalize_response(data)
      expect(res[:usage][:tokens_prompt]).to eq(4)
      expect(res[:usage][:tokens_completion]).to eq(6)
      expect(res[:usage][:tps]).to eq(12.0)
    end

    it "falls back to estimation when neither usage nor timings are present" do
      res = dialect.normalize_response(
        { "choices" => [{ "message" => { "content" => "hi" } }] },
        fallback_text: "abcd",
        fallback_messages_text: "abcdefgh"
      )
      expect(res[:usage][:tokens_completion]).to eq(1)
      expect(res[:usage][:tokens_prompt]).to eq(2)
    end

    it "records the detected reasoning field in metadata" do
      data = { "choices" => [{ "message" => { "content" => "x", "reasoning" => "because" } }] }
      res = dialect.normalize_response(data)
      expect(res[:reasoning]).to eq("because")
      expect(res[:metadata]).to eq("reasoning_field" => "reasoning")
    end

    it "prefers reasoning_content over other reasoning fields" do
      data = { "choices" => [{ "message" => { "reasoning_content" => "a", "reasoning" => "b" } }] }
      res = dialect.normalize_response(data)
      expect(res[:reasoning]).to eq("a")
      expect(res[:metadata]).to eq("reasoning_field" => "reasoning_content")
    end

    it "omits the reasoning_field key when there is no reasoning" do
      data = { "choices" => [{ "message" => { "content" => "x" } }] }
      expect(dialect.normalize_response(data)[:metadata]).to eq({})
    end

    it "surfaces the provider-echoed model in metadata" do
      data = { "choices" => [{ "message" => { "content" => "x" } }], "model" => "deepseek-v4-pro" }
      expect(dialect.normalize_response(data)[:metadata]).to eq("model" => "deepseek-v4-pro")
    end

    it "omits the model key when the response does not echo one" do
      data = { "choices" => [{ "message" => { "content" => "x" } }] }
      expect(dialect.normalize_response(data)[:metadata]).not_to have_key("model")
    end
  end

  describe "#apply_reasoning_strategies!" do
    let(:messages) { [ { role: "assistant", content: "answer", _sl_reasoning: "because" } ] }

    it "sends reasoning in its own field by default rather than welding it into content" do
      dialect.apply_reasoning_strategies!(messages, nil)

      expect(messages.first[:reasoning_content]).to eq("because")
      expect(messages.first[:content]).to eq("answer")
    end

    it "honours an explicit [:xml] override" do
      dialect.apply_reasoning_strategies!(messages, [ :xml ])
      expect(messages.first[:content]).to eq("<think>\nbecause\n</think>\nanswer")
    end

    it "sends no reasoning at all for an explicit empty array" do
      dialect.apply_reasoning_strategies!(messages, [])
      expect(messages.first).to eq(role: "assistant", content: "answer")
    end

    it "returns the carry report" do
      expect(dialect.apply_reasoning_strategies!(messages, nil))
        .to eq(chars: 7, inline_chars: 0, messages: 1)
    end
  end
end
