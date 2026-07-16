require "rails_helper"

RSpec.describe SolidLoop::Middlewares::ToolCallXmlParser do
  subject(:middleware) { described_class.new(->(_env) { }) }

  describe "#extract_from_legacy_xml (private)" do
    def extract(content, model = "test-model")
      middleware.send(:extract_from_legacy_xml, content, model)
    end

    it "parses <tool_call> JSON blocks" do
      content = %(Sure. <tool_call>{"name": "list_files", "arguments": {"path": "/"}}</tool_call>)
      calls = extract(content)
      expect(calls.size).to eq(1)
      expect(calls.first["function"]).to eq("name" => "list_files", "arguments" => { "path" => "/" }.to_json)
      expect(calls.first["id"]).to start_with("xml_")
    end

    it "skips blocks that contain invalid JSON" do
      content = "<tool_call>not json</tool_call>"
      expect(extract(content)).to eq([])
    end

    it "deduplicates identical tool calls" do
      json = %({"name": "run", "arguments": {"x": 1}})
      content = "<tool_call>#{json}</tool_call><tool_call>#{json}</tool_call>"
      expect(extract(content).size).to eq(1)
    end

    it "returns an empty array when there are no tool call blocks" do
      expect(extract("just some text")).to eq([])
    end

    it "parses deepseek action/action_input JSON code fences when no xml tool calls exist" do
      content = <<~TEXT
        Here is the plan.
        ```json
        {"action": "search", "action_input": {"query": "cats"}}
        ```
      TEXT
      calls = extract(content, "deepseek-chat")
      expect(calls.size).to eq(1)
      expect(calls.first["function"]).to eq("name" => "search", "arguments" => { "query" => "cats" }.to_json)
      expect(calls.first["id"]).to start_with("json_")
    end

    it "ignores deepseek json fences for non-deepseek models" do
      content = <<~TEXT
        ```json
        {"action": "search", "action_input": {"query": "cats"}}
        ```
      TEXT
      expect(extract(content, "gpt-4o")).to eq([])
    end
  end

  describe "#call" do
    include ActiveJob::TestHelper

    let(:loop_record) { create(:solid_loop_loop, status: "completed") }
    let(:assistant_message) do
      create(:solid_loop_message, loop: loop_record, role: "assistant",
             content: %(Working. <tool_call>{"name": "check_task", "arguments": {"path": "out.txt"}}</tool_call>))
    end

    let(:env) do
      # Mirror the real pipeline: the LLM job claims with a token, which the
      # revival stamps onto the now-`running` loop (satisfying the
      # `running_requires_token` invariant).
      env = SolidLoop::Pipeline::Context.new(loop_id: loop_record.id, execution_token: SecureRandom.uuid)
      env.assistant_message = assistant_message
      env.agent = loop_record.agent
      env.payload = { model: "test-model" }
      env
    end

    around do |example|
      old = ActiveJob::Base.queue_adapter
      ActiveJob::Base.queue_adapter = :test
      example.run
      ActiveJob::Base.queue_adapter = old
    end

    it "extracts xml tool calls, revives the loop and enqueues execution jobs" do
      expect {
        described_class.new(->(_e) { }).call(env)
      }.to have_enqueued_job(SolidLoop::ToolExecutionJob)

      expect(loop_record.reload.status).to eq("running")
      atc = assistant_message.tool_calls.reload.first
      expect(atc.function_name).to eq("check_task")
      expect(atc.arguments).to eq("path" => "out.txt")
    end

    it "records a tool error message when the xml arguments are not valid JSON" do
      # `arguments` is serialized to JSON, so an object value round-trips fine;
      # simulate a raw-string that fails JSON.parse inside the create branch.
      allow(JSON).to receive(:parse).and_call_original
      allow(JSON).to receive(:parse).with('{"path":"out.txt"}').and_raise(JSON::ParserError.new("bad"))

      described_class.new(->(_e) { }).call(env)

      tool_msg = loop_record.messages.reload.find { |m| m.role == "tool" }
      expect(tool_msg).to be_present
      expect(tool_msg.content).to include("Invalid JSON in tool call arguments")
    end

    it "does nothing when content has no legacy xml tool calls" do
      assistant_message.update!(content: "just a plain answer")
      described_class.new(->(_e) { }).call(env)
      expect(assistant_message.tool_calls.reload).to be_empty
      expect(loop_record.reload.status).to eq("completed")
    end
  end
end
