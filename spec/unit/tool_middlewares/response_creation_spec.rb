require "rails_helper"

RSpec.describe SolidLoop::ToolMiddlewares::ResponseCreation do
  include ActiveJob::TestHelper

  let(:execution_token) { SecureRandom.uuid }
  let(:loop_record) { create(:solid_loop_loop, status: "running", execution_token: execution_token) }
  let(:message) { create(:solid_loop_message, loop: loop_record, role: "assistant") }
  let(:first_call) { create(:solid_loop_tool_call, message: message, executed_at: Time.current) }
  let(:second_call) { create(:solid_loop_tool_call, message: message, executed_at: Time.current) }

  def build_env(tool_call, result)
    env = SolidLoop::Pipeline::ToolContext.new(tool_call_id: tool_call.id)
    env.tool_call = tool_call
    env.message = message
    env.loop = loop_record
    env.agent = loop_record.agent
    env.execution_token = execution_token
    env.result = result
    env
  end

  context "in parallel mode (default)" do
    it "does not chain the next call and only completes once every result exists" do
      first_call
      second_call

      # First result lands: the sibling call is already in flight, so nothing is
      # chained and the LLM turn is withheld until all results exist.
      expect {
        described_class.new(->(_env) { }).call(build_env(first_call, "first"))
      }.not_to have_enqueued_job(SolidLoop::ToolExecutionJob)
      expect(enqueued_jobs.none? { |job| job[:job] == SolidLoop::LlmCompletionJob }).to be(true)
      expect(loop_record.reload.status).to eq("running")

      # Final result lands: the completion gate fires exactly once.
      expect {
        described_class.new(->(_env) { }).call(build_env(second_call, "second"))
      }.to have_enqueued_job(SolidLoop::LlmCompletionJob).with(loop_record.id).exactly(:once)
      expect(loop_record.reload.status).to eq("queued")
    end

    it "commits the response, the state advance and the LLM job atomically" do
      first_call
      second_call
      create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: first_call.tool_call_id)
      allow(SolidLoop::LlmCompletionJob).to receive(:perform_later).and_raise(RuntimeError, "backend down")

      expect {
        described_class.new(->(_env) { }).call(build_env(second_call, "second"))
      }.to raise_error(RuntimeError, "backend down")

      # The enqueue failure rolls back the whole advance: no tool response,
      # no queued status — nothing half-committed.
      expect(loop_record.messages.where(role: :tool, tool_call_id: second_call.tool_call_id)).to be_empty
      expect(loop_record.reload.status).to eq("running")
      expect(loop_record.execution_token).to eq(execution_token)
    end

    it "queues the LLM turn only once even if the final job is replayed" do
      first_call
      second_call
      create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: first_call.tool_call_id)
      env = build_env(second_call, "second")

      expect {
        described_class.new(->(_env) { }).call(env)
        described_class.new(->(_env) { }).call(env)
      }.to have_enqueued_job(SolidLoop::LlmCompletionJob).with(loop_record.id).exactly(:once)

      responses = loop_record.messages.where(role: :tool, tool_call_id: second_call.tool_call_id)
      expect(responses.count).to eq(1)
      expect(loop_record.reload.status).to eq("queued")
    end
  end

  context "in sequential mode" do
    before { loop_record.update!(state: { "sequential_tool_calls" => true }) }

    it "dispatches tool calls one at a time in model order" do
      first_call
      second_call

      expect {
        described_class.new(->(_env) { }).call(build_env(first_call, "first"))
      }.to have_enqueued_job(SolidLoop::ToolExecutionJob).with(second_call.id, execution_token)

      expect(loop_record.reload.status).to eq("running")
      expect(enqueued_jobs.none? { |job| job[:job] == SolidLoop::LlmCompletionJob }).to be(true)
    end

    it "queues one LLM turn after the final result" do
      first_call
      second_call
      create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: first_call.tool_call_id)

      expect {
        described_class.new(->(_env) { }).call(build_env(second_call, "second"))
      }.to have_enqueued_job(SolidLoop::LlmCompletionJob).with(loop_record.id).exactly(:once)

      expect(loop_record.reload.status).to eq("queued")
    end
  end

  it "keeps a concurrent pause and does not continue" do
    first_call
    loop_record.update!(status: "paused", execution_token: nil)

    expect {
      described_class.new(->(_env) { }).call(build_env(first_call, "done"))
    }.not_to have_enqueued_job(SolidLoop::LlmCompletionJob)

    expect(loop_record.reload.status).to eq("paused")
  end

  it "broadcasts a newly created response when observation is enabled" do
    first_call
    loop_record.update!(observe_enabled: true)

    expect {
      described_class.new(->(_env) { }).call(build_env(first_call, "done"))
    }.to have_enqueued_job(SolidLoop::ObserveBroadcastJob)
  end
end
