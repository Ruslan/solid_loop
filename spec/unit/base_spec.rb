require "rails_helper"

RSpec.describe SolidLoop::Base, type: :unit do
  include ActiveJob::TestHelper

  let(:loop_record) do
    TestAgent.create!(subject: nil, message: "Hello")
  end

  let(:agent) { TestAgent.new(loop_record) }

  describe "#sequential_tool_calls?" do
    it "defaults to false (parallel tool execution)" do
      expect(SolidLoop::Base.new(loop_record).sequential_tool_calls?).to be(false)
      expect(agent.sequential_tool_calls?).to be(false)
    end

    it "can be opted into per agent" do
      loop_record.update!(state: { "sequential_tool_calls" => true })
      expect(TestAgent.new(loop_record).sequential_tool_calls?).to be(true)
    end
  end

  describe ".start!" do
    it "commits the queued state and the first LLM job atomically" do
      allow(SolidLoop::LlmCompletionJob).to receive(:perform_later).and_raise(RuntimeError, "backend down")

      expect {
        TestAgent.start!(subject: nil, message: "Hello")
      }.to raise_error(RuntimeError, "backend down")

      expect(SolidLoop::Loop.order(:id).last.status).to eq("init")
    end
  end

  describe "#pause!" do
    it "sets loop status to paused" do
      agent.pause!
      expect(loop_record.reload.status).to eq("paused")
    end

    it "does not regress a terminal loop" do
      loop_record.update!(status: "completed")

      expect(agent.pause!).to be(false)
      expect(loop_record.reload.status).to eq("completed")
    end
  end

  describe "#resume!" do
    it "returns false when loop is running" do
      loop_record.update!(status: "running", execution_token: SecureRandom.uuid)
      expect(agent.resume!).to be false
    end

    it "returns false when loop is queued" do
      loop_record.update!(status: "queued")
      expect(agent.resume!).to be false
    end

    it "re-queues and returns true from paused" do
      loop_record.update!(status: "paused")
      expect(agent.resume!).to be true
      expect(loop_record.reload.status).to eq("queued")
    end

    it "re-queues and returns true from failed" do
      loop_record.update!(status: "failed", error_message: "something went wrong")
      expect(agent.resume!).to be true
      loop_record.reload
      expect(loop_record.status).to eq("queued")
      expect(loop_record.error_message).to be_nil
    end

    it "raises when the loop is admin frozen" do
      loop_record.update!(status: "paused", frozen_at: Time.current)

      expect { agent.resume! }
        .to raise_error(StandardError, "Unfreeze in admin UI before resuming this loop")
    end

    it "re-enqueues every unresolved tool call in parallel mode instead of a new LLM turn" do
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      first = create(:solid_loop_tool_call, message: assistant)
      second = create(:solid_loop_tool_call, message: assistant)
      loop_record.update!(status: "paused")

      expect {
        expect(agent.resume!).to be(true)
      }.to have_enqueued_job(SolidLoop::ToolExecutionJob).exactly(:twice)

      enqueued_tool_ids = enqueued_jobs
        .select { |job| job[:job] == SolidLoop::ToolExecutionJob }
        .map { |job| job[:args].first }
      expect(enqueued_tool_ids).to match_array([ first.id, second.id ])
      expect(loop_record.reload.status).to eq("running")
      expect(loop_record.execution_token).to be_present
      expect(enqueued_jobs.none? { |job| job[:job] == SolidLoop::LlmCompletionJob }).to be(true)
    end

    it "re-enqueues only the first unresolved tool in sequential mode" do
      loop_record.update!(state: { "sequential_tool_calls" => true })
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      first = create(:solid_loop_tool_call, message: assistant)
      create(:solid_loop_tool_call, message: assistant)
      loop_record.update!(status: "paused")

      expect {
        expect(agent.resume!).to be(true)
      }.to have_enqueued_job(SolidLoop::ToolExecutionJob).with(first.id, kind_of(String)).exactly(:once)

      expect(loop_record.reload.status).to eq("running")
    end

    it "only resumes the unresolved suffix of a tool turn" do
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      first = create(:solid_loop_tool_call, message: assistant)
      second = create(:solid_loop_tool_call, message: assistant)
      create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: first.tool_call_id)
      loop_record.update!(status: "paused")

      expect {
        agent.resume!
      }.to have_enqueued_job(SolidLoop::ToolExecutionJob).with(second.id, kind_of(String))
    end

    it "falls back to an LLM turn when every tool has a response" do
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      tool_call = create(:solid_loop_tool_call, message: assistant)
      create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: tool_call.tool_call_id)
      loop_record.update!(status: "paused")

      expect { agent.resume! }.to have_enqueued_job(SolidLoop::LlmCompletionJob).with(loop_record.id)
      expect(loop_record.reload.status).to eq("queued")
    end

    it "does not resurrect an old unresolved tool turn after a newer user message" do
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      create(:solid_loop_tool_call, message: assistant)
      create(:solid_loop_message, loop: loop_record, role: "user", content: "new direction")
      loop_record.update!(status: "paused")

      expect { agent.resume! }.to have_enqueued_job(SolidLoop::LlmCompletionJob).with(loop_record.id)
      expect(enqueued_jobs.none? { |job| job[:job] == SolidLoop::ToolExecutionJob }).to be(true)
    end

    it "does not resurrect an old tool turn when the conversation tail is a later assistant message" do
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      create(:solid_loop_tool_call, message: assistant)
      create(:solid_loop_message, loop: loop_record, role: "assistant", content: "final answer")
      loop_record.update!(status: "paused")

      expect { agent.resume! }.to have_enqueued_job(SolidLoop::LlmCompletionJob).with(loop_record.id)
      expect(enqueued_jobs.none? { |job| job[:job] == SolidLoop::ToolExecutionJob }).to be(true)
      expect(loop_record.reload.status).to eq("queued")
    end

    it "rolls back the resume atomically when the tool job cannot be enqueued" do
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      create(:solid_loop_tool_call, message: assistant)
      loop_record.update!(status: "paused")
      allow(SolidLoop::ToolExecutionJob).to receive(:perform_later).and_raise(RuntimeError, "backend down")

      expect { agent.resume! }.to raise_error(RuntimeError, "backend down")

      loop_record.reload
      expect(loop_record.status).to eq("paused")
      expect(loop_record.execution_token).to be_nil
    end

    it "allows only one of two stale agent instances to resume" do
      loop_record.update!(status: "paused")
      other_agent = TestAgent.new(SolidLoop::Loop.find(loop_record.id))

      expect(agent.resume!).to be(true)
      expect(other_agent.resume!).to be(false)
    end
  end
end
