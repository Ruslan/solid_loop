require "rails_helper"

RSpec.describe SolidLoop::Dialects::Gemini do
  subject(:dialect) { described_class.new }

  describe "#completion_url" do
    it "appends the models path and strips trailing slashes" do
      expect(dialect.completion_url("https://gen.googleapis.com//")).to eq("https://gen.googleapis.com/v1beta/models")
    end
  end

  describe "#auth_headers" do
    it "returns an empty hash because gemini uses a query param" do
      expect(dialect.auth_headers("secret")).to eq({})
    end
  end

  describe "#render_payload" do
    it "maps user messages into contents and applies generationConfig" do
      payload = dialect.render_payload(
        messages: [{ role: "user", content: "Hello" }],
        temperature: 0.5,
        max_tokens: 256
      )

      expect(payload[:contents]).to eq([{ role: "user", parts: [{ text: "Hello" }] }])
      expect(payload[:generationConfig]).to eq(temperature: 0.5, maxOutputTokens: 256)
    end

    it "omits blank generationConfig values" do
      payload = dialect.render_payload(messages: [{ role: "user", content: "Hi" }])
      expect(payload[:generationConfig]).to eq({})
    end

    it "renames the assistant role to model and includes reasoning parts and tool calls" do
      payload = dialect.render_payload(
        messages: [
          {
            role: "assistant",
            content: "sure",
            thought: "let me think",
            thought_signature: "sig-1",
            tool_calls: [{ function: { name: "search", arguments: { q: "cats" }.to_json } }]
          }
        ]
      )

      content = payload[:contents].first
      expect(content[:role]).to eq("model")
      expect(content[:parts]).to include({ thought: true, text: "let me think", thoughtSignature: "sig-1" })
      expect(content[:parts]).to include({ text: "sure" })
      fc = content[:parts].find { |p| p[:functionCall] }
      expect(fc[:functionCall]).to eq(name: "search", args: { "q" => "cats" })
    end

    it "renders signed reasoning after applying the Gemini strategy" do
      messages = [ {
        role: "assistant",
        content: "answer",
        _sl_reasoning: "let me think",
        _sl_signature: "sig-123"
      } ]

      dialect.apply_reasoning_strategies!(messages, [ :gemini_signed ])
      payload = dialect.render_payload(messages: messages)

      expect(payload.dig(:contents, 0, :parts, 0)).to eq(
        thought: true,
        text: "let me think",
        thoughtSignature: "sig-123"
      )
    end

    it "sends no reasoning part when the message never captured a signature" do
      messages = [ { role: "assistant", content: "answer", _sl_reasoning: "let me think" } ]

      dialect.apply_reasoning_strategies!(messages, [ :gemini_signed ])
      payload = dialect.render_payload(messages: messages)

      expect(payload.dig(:contents, 0, :parts)).to eq([ { text: "answer" } ])
    end

    it "maps a tool message into a functionResponse user turn" do
      payload = dialect.render_payload(
        messages: [{ role: "tool", name: "search", content: "results" }]
      )
      expect(payload[:contents].first).to eq(
        role: "user",
        parts: [{ functionResponse: { name: "search", response: { content: "results" } } }]
      )
    end

    it "maps tool declarations under function_declarations" do
      payload = dialect.render_payload(
        messages: [],
        tools: [{ function: { name: "f", description: "d", parameters: { type: "object" } } }]
      )
      expect(payload[:tools]).to eq([
        { function_declarations: [{ name: "f", description: "d", parameters: { type: "object" } }] }
      ])
    end
  end

  describe "#extract_message_data" do
    it "extracts text, thought, tool calls and thought signature" do
      data = {
        "candidates" => [
          {
            "content" => {
              "parts" => [
                { "thought" => true, "text" => "reasoning", "thoughtSignature" => "sig-123" },
                { "text" => "answer" },
                { "functionCall" => { "name" => "run", "args" => { "x" => 1 } } }
              ]
            }
          }
        ]
      }

      res = dialect.extract_message_data(data)
      expect(res[:content]).to eq("answer")
      expect(res[:reasoning]).to eq("reasoning")
      expect(res[:metadata]).to eq("thought_signature" => "sig-123")
      tc = res[:tool_calls].first
      expect(tc["function"]).to eq("name" => "run", "arguments" => { "x" => 1 }.to_json)
      expect(tc["id"]).to be_present
    end

    it "returns empty metadata when there is no candidate content" do
      res = dialect.extract_message_data({})
      expect(res[:content]).to be_nil
      expect(res[:tool_calls]).to eq([])
      expect(res[:metadata]).to eq({})
    end
  end

  describe "#normalize_response" do
    it "parses gemini usageMetadata" do
      data = {
        "candidates" => [{ "content" => { "parts" => [{ "text" => "hi" }] } }],
        "usageMetadata" => { "promptTokenCount" => 8, "candidatesTokenCount" => 2, "totalTokenCount" => 10 }
      }
      res = dialect.normalize_response(data)
      expect(res[:content]).to eq("hi")
      expect(res[:usage][:tokens_prompt]).to eq(8)
      expect(res[:usage][:tokens_completion]).to eq(2)
      expect(res[:usage][:tokens_total]).to eq(10)
    end

    it "falls back to estimation when usageMetadata is absent" do
      res = dialect.normalize_response(
        { "candidates" => [] },
        fallback_text: "abcd",
        fallback_messages_text: "abcdefgh"
      )
      expect(res[:usage][:tokens_completion]).to eq(1)
      expect(res[:usage][:tokens_prompt]).to eq(2)
    end

    it "surfaces the provider-echoed modelVersion in metadata alongside candidate metadata" do
      data = {
        "candidates" => [
          { "content" => { "parts" => [ { "text" => "hi", "thoughtSignature" => "sig-9" } ] } }
        ],
        "modelVersion" => "gemini-2.5-pro"
      }
      res = dialect.normalize_response(data)
      expect(res[:metadata]).to eq("thought_signature" => "sig-9", "model" => "gemini-2.5-pro")
    end
  end
  describe "reasoning effort" do
    it "renders an upper-cased thinkingLevel under thinkingConfig" do
      payload = dialect.render_payload(
        messages: [ { role: "user", content: "Hi" } ],
        reasoning_effort: "low"
      )
      expect(payload[:generationConfig][:thinkingConfig]).to eq(thinkingLevel: "LOW")
    end

    it "omits thinkingConfig entirely when no effort is set" do
      payload = dialect.render_payload(messages: [ { role: "user", content: "Hi" } ])
      expect(payload[:generationConfig]).not_to have_key(:thinkingConfig)
    end
  end

  describe "#apply_reasoning_strategies!" do
    it "signs the thought by default and drops it when no signature was captured" do
      signed   = [ { role: "assistant", content: "a", _sl_reasoning: "r", _sl_signature: "sig" } ]
      unsigned = [ { role: "assistant", content: "a", _sl_reasoning: "r" } ]

      dialect.apply_reasoning_strategies!(signed, nil)
      dialect.apply_reasoning_strategies!(unsigned, nil)

      expect(signed.first).to eq(role: "assistant", content: "a", thought: "r", thought_signature: "sig")
      expect(unsigned.first).to eq(role: "assistant", content: "a")
    end
  end
end
