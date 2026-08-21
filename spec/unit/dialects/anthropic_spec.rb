require "rails_helper"

RSpec.describe SolidLoop::Dialects::Anthropic do
  subject(:dialect) { described_class.new }

  describe "#completion_url" do
    it "appends the messages path and strips trailing slashes" do
      expect(dialect.completion_url("https://api.anthropic.com///")).to eq("https://api.anthropic.com/v1/messages")
    end
  end

  describe "#auth_headers" do
    it "includes the api key when a token is present" do
      expect(dialect.auth_headers("secret")).to eq(
        "anthropic-version" => "2023-06-01",
        "x-api-key" => "secret"
      )
    end

    it "omits the api key when the token is blank" do
      expect(dialect.auth_headers("")).to eq("anthropic-version" => "2023-06-01")
    end
  end

  describe "#render_payload" do
    it "extracts the system message out of the messages array" do
      payload = dialect.render_payload(
        model: "claude-3-5-sonnet",
        messages: [
          { role: "system", content: "You are helpful." },
          { role: "user", content: "Hello" }
        ]
      )

      expect(payload[:system]).to eq("You are helpful.")
      expect(payload[:model]).to eq("claude-3-5-sonnet")
      expect(payload[:max_tokens]).to eq(64_000)
      expect(payload[:messages]).to eq([{ role: "user", content: "Hello" }])
    end

    it "defaults max_tokens and omits temperature when not provided" do
      payload = dialect.render_payload(messages: [{ role: "user", content: "Hi" }])
      expect(payload[:max_tokens]).to eq(64_000)
      expect(payload).not_to have_key(:temperature)
      expect(payload).not_to have_key(:system)
    end

    it "passes through temperature and max_tokens when present" do
      payload = dialect.render_payload(
        messages: [{ role: "user", content: "Hi" }],
        temperature: 0.7,
        max_tokens: 1024
      )
      expect(payload[:temperature]).to eq(0.7)
      expect(payload[:max_tokens]).to eq(1024)
    end

    it "maps an assistant message with reasoning, text and tool calls into content blocks" do
      payload = dialect.render_payload(
        messages: [
          {
            role: "assistant",
            content: "Let me check.",
            thinking: "thinking hard",
            thinking_signature: "sig-1",
            tool_calls: [
              { id: "toolu_1", function: { name: "list_files", arguments: { path: "/" }.to_json } }
            ]
          }
        ]
      )

      content = payload[:messages].first[:content]
      expect(content).to include({ type: "thinking", thinking: "thinking hard", signature: "sig-1" })
      expect(content).to include({ type: "text", text: "Let me check." })
      tool_use = content.find { |b| b[:type] == "tool_use" }
      expect(tool_use).to include(id: "toolu_1", name: "list_files", input: { "path" => "/" })
    end

    it "keeps hash arguments as-is when they are not JSON strings" do
      payload = dialect.render_payload(
        messages: [
          {
            role: "assistant",
            tool_calls: [{ id: "t", function: { name: "f", arguments: { a: 1 } } }]
          }
        ]
      )
      tool_use = payload[:messages].first[:content].find { |b| b[:type] == "tool_use" }
      expect(tool_use[:input]).to eq({ a: 1 })
    end

    it "maps a tool message into a user tool_result block using tool_call_id" do
      payload = dialect.render_payload(
        messages: [{ role: "tool", tool_call_id: "toolu_1", content: "file contents" }]
      )

      msg = payload[:messages].first
      expect(msg[:role]).to eq("user")
      expect(msg[:content]).to eq([{ type: "tool_result", tool_use_id: "toolu_1", content: "file contents" }])
    end

    it "merges consecutive tool_result user messages into one message" do
      payload = dialect.render_payload(
        messages: [
          { role: "tool", tool_call_id: "a", content: "res a" },
          { role: "tool", tool_call_id: "b", content: "res b" }
        ]
      )

      expect(payload[:messages].size).to eq(1)
      expect(payload[:messages].first[:content].map { |b| b[:tool_use_id] }).to eq(%w[a b])
    end

    it "does not merge tool_result messages separated by an assistant turn" do
      payload = dialect.render_payload(
        messages: [
          { role: "tool", tool_call_id: "a", content: "res a" },
          { role: "assistant", content: "ok" },
          { role: "tool", tool_call_id: "b", content: "res b" }
        ]
      )
      expect(payload[:messages].size).to eq(3)
    end

    it "maps tools into anthropic tool specs with an input_schema fallback" do
      payload = dialect.render_payload(
        messages: [],
        tools: [
          { function: { name: "do_thing", description: "does", parameters: { type: "object", properties: { x: {} } } } },
          { function: { name: "no_params" } }
        ]
      )

      expect(payload[:tools].first).to eq(
        name: "do_thing",
        description: "does",
        input_schema: { type: "object", properties: { x: {} } }
      )
      expect(payload[:tools].last[:input_schema]).to eq(type: "object", properties: {})
    end
  end

  describe "#extract_message_data" do
    it "pulls text, thinking and tool_use blocks apart" do
      data = {
        "content" => [
          { "type" => "thinking", "thinking" => "hmm" },
          { "type" => "text", "text" => "answer" },
          { "type" => "tool_use", "id" => "toolu_9", "name" => "run", "input" => { "cmd" => "ls" } }
        ]
      }

      res = dialect.extract_message_data(data)
      expect(res[:content]).to eq("answer")
      expect(res[:reasoning]).to eq("hmm")
      expect(res[:tool_calls]).to eq([
        {
          "id" => "toolu_9",
          "type" => "function",
          "function" => { "name" => "run", "arguments" => { "cmd" => "ls" }.to_json }
        }
      ])
    end

    it "handles missing content gracefully" do
      res = dialect.extract_message_data({})
      expect(res[:content]).to be_nil
      expect(res[:tool_calls]).to eq([])
    end

    it "serializes empty tool input to {}" do
      data = { "content" => [{ "type" => "tool_use", "id" => "t", "name" => "n" }] }
      expect(dialect.extract_message_data(data)[:tool_calls].first["function"]["arguments"]).to eq("{}")
    end
  end

  describe "#normalize_response" do
    it "parses the anthropic usage hash" do
      data = {
        "content" => [{ "type" => "text", "text" => "hi" }],
        "usage" => { "input_tokens" => 10, "output_tokens" => 5, "cache_read_input_tokens" => 3 }
      }

      res = dialect.normalize_response(data)
      expect(res[:content]).to eq("hi")
      expect(res[:usage][:tokens_prompt]).to eq(10)
      expect(res[:usage][:tokens_completion]).to eq(5)
      expect(res[:usage][:tokens_total]).to eq(15)
      expect(res[:usage][:tokens_prompt_cached]).to eq(3)
      expect(res[:metadata]).to eq({})
    end

    it "falls back to token estimation when usage is not a hash" do
      res = dialect.normalize_response(
        { "content" => [] },
        fallback_text: "abcd",
        fallback_messages_text: "abcdefgh"
      )
      expect(res[:usage][:tokens_completion]).to eq(1)
      expect(res[:usage][:tokens_prompt]).to eq(2)
    end

    it "surfaces the provider-echoed model in metadata" do
      data = { "content" => [{ "type" => "text", "text" => "hi" }], "model" => "claude-served" }
      expect(dialect.normalize_response(data)[:metadata]).to eq("model" => "claude-served")
    end
  end
  describe "reasoning effort" do
    it "nests the level under output_config" do
      payload = dialect.render_payload(
        messages: [ { role: "user", content: "Hi" } ],
        reasoning_effort: "xhigh"
      )
      expect(payload[:output_config]).to eq(effort: "xhigh")
    end

    it "omits output_config entirely when no effort is set" do
      payload = dialect.render_payload(messages: [ { role: "user", content: "Hi" } ])
      expect(payload).not_to have_key(:output_config)
    end
  end

  describe "#apply_reasoning_strategies!" do
    it "returns a signed thinking block by default, leaving the body alone" do
      messages = [ { role: "assistant", content: "answer", _sl_reasoning: "because", _sl_signature: "sig" } ]
      dialect.apply_reasoning_strategies!(messages, nil)

      expect(messages.first)
        .to eq(role: "assistant", content: "answer", thinking: "because", thinking_signature: "sig")
    end

    it "sends no reasoning at all when no signature was captured" do
      messages = [ { role: "assistant", content: "answer", _sl_reasoning: "because" } ]
      dialect.apply_reasoning_strategies!(messages, nil)

      expect(messages.first).to eq(role: "assistant", content: "answer")
    end

    it "still welds into content for an explicit [:xml] override" do
      messages = [ { role: "assistant", content: "answer", _sl_reasoning: "because" } ]
      dialect.apply_reasoning_strategies!(messages, [ :xml ])

      expect(messages.first[:content]).to eq("<think>\nbecause\n</think>\nanswer")
    end
  end

  describe "#extract_message_data" do
    it "captures the signature the server issued with the thinking block" do
      data = { "content" => [
        { "type" => "thinking", "thinking" => "hmm", "signature" => "sig-abc" },
        { "type" => "text", "text" => "answer" }
      ] }

      res = dialect.extract_message_data(data)
      expect(res[:reasoning]).to eq("hmm")
      expect(res[:metadata]).to eq("thought_signature" => "sig-abc")
    end

    it "omits the signature key when the block carries none" do
      data = { "content" => [ { "type" => "text", "text" => "answer" } ] }
      expect(dialect.extract_message_data(data)[:metadata]).to eq({})
    end
  end
end
