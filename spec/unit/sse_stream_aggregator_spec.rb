require "rails_helper"

RSpec.describe SolidLoop::SseStreamAggregator do
  subject(:aggregator) { described_class.new }

  def feed(hash)
    aggregator.ingest("data: #{hash.to_json}\n\n")
  end

  it "ignores blank chunks" do
    expect { aggregator.ingest("") }.not_to change(aggregator, :result)
  end

  it "maps the streaming delta key onto a message key" do
    feed(choices: [{ "index" => 0, "delta" => { "role" => "assistant", "content" => "Hi" } }])
    expect(aggregator.result["choices"][0]).to have_key("message")
    expect(aggregator.result["choices"][0]["message"]["content"]).to eq("Hi")
  end

  it "concatenates content across successive delta chunks" do
    feed(choices: [{ "index" => 0, "delta" => { "content" => "Hel" } }])
    feed(choices: [{ "index" => 0, "delta" => { "content" => "lo" } }])
    expect(aggregator.result["choices"][0]["message"]["content"]).to eq("Hello")
  end

  it "concatenates reasoning fields but overwrites non-concat string fields" do
    feed(choices: [{ "index" => 0, "delta" => { "reasoning_content" => "th" }, "finish_reason" => "a" }])
    feed(choices: [{ "index" => 0, "delta" => { "reasoning_content" => "ink" }, "finish_reason" => "stop" }])
    choice = aggregator.result["choices"][0]
    expect(choice["message"]["reasoning_content"]).to eq("think")
    expect(choice["finish_reason"]).to eq("stop")
  end

  it "merges indexed tool_call arrays and concatenates their arguments" do
    feed(choices: [{ "index" => 0, "delta" => {
      "tool_calls" => [{ "index" => 0, "id" => "call_1", "function" => { "name" => "f", "arguments" => "{\"a\":" } }]
    } }])
    feed(choices: [{ "index" => 0, "delta" => {
      "tool_calls" => [{ "index" => 0, "function" => { "arguments" => "1}" } }]
    } }])

    tool_call = aggregator.result["choices"][0]["message"]["tool_calls"][0]
    expect(tool_call["id"]).to eq("call_1")
    expect(tool_call["function"]["name"]).to eq("f")
    expect(tool_call["function"]["arguments"]).to eq("{\"a\":1}")
  end

  it "keeps distinct tool call indexes sorted when merged across chunks" do
    feed(choices: [{ "index" => 0, "delta" => { "tool_calls" => [{ "index" => 1, "id" => "b" }] } }])
    feed(choices: [{ "index" => 0, "delta" => { "tool_calls" => [{ "index" => 0, "id" => "a" }] } }])
    ids = aggregator.result["choices"][0]["message"]["tool_calls"].map { |t| t["id"] }
    expect(ids).to eq(%w[a b])
  end

  it "replaces the array when elements are not indexed hashes" do
    feed(tags: %w[one])
    feed(tags: %w[two three])
    expect(aggregator.result["tags"]).to eq(%w[two three])
  end

  it "ignores invalid JSON payloads" do
    aggregator.ingest("data: {not valid json\n\n")
    expect(aggregator.result).to eq({})
  end

  describe "#done?" do
    it "is false with no choices" do
      expect(aggregator.done?).to be(false)
    end

    it "is true once a choice reports a finish_reason" do
      feed(choices: [{ "index" => 0, "delta" => { "content" => "x" }, "finish_reason" => "stop" }])
      expect(aggregator.done?).to be(true)
    end

    it "is true after the [DONE] sentinel" do
      aggregator.ingest("data: [DONE]\n\n")
      expect(aggregator.done?).to be(true)
    end
  end
end
