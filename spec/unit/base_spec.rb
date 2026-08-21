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
  describe "#llm_params" do
    it "defaults to an empty hash so the built payload is unchanged" do
      expect(agent.llm_params).to eq({})
    end
  end

  describe "#reasoning_effort" do
    it "defaults to nil so nothing is sent unless the host opts in" do
      expect(agent.reasoning_effort).to be_nil
    end
  end

  describe "#reasoning_strategies" do
    it "defaults to nil so the dialect picks the shape its provider has a slot for" do
      expect(agent.reasoning_strategies).to be_nil
    end
  end

  describe "#max_tokens" do
    it "defaults to nil so no cap is sent unless the host opts in" do
      expect(agent.max_tokens).to be_nil
    end
  end

  describe "#resume! orphaned shell cleanup" do
    it "fails and hides an assistant shell left processing by a dead generation" do
      loop_record.update!(status: "failed", error_message: "boom")
      orphan = loop_record.messages.create!(
        role: "assistant", status: "processing", content: "partial", is_hidden: true
      )

      expect(agent.resume!).to be(true)

      orphan.reload
      expect(orphan.status).to eq("failed")
      expect(orphan.is_hidden).to be(true)
    end

    it "leaves resolved messages untouched" do
      loop_record.update!(status: "paused")
      done = loop_record.messages.create!(
        role: "assistant", status: "success", content: "kept", is_hidden: false
      )

      agent.resume!

      done.reload
      expect(done.status).to eq("success")
      expect(done.is_hidden).to be(false)
    end

    it "does not touch shells when the loop is not resumable" do
      loop_record.update!(status: "running", execution_token: SecureRandom.uuid)
      live = loop_record.messages.create!(
        role: "assistant", status: "processing", content: "", is_hidden: true
      )

      expect(agent.resume!).to be(false)
      expect(live.reload.status).to eq("processing")
    end
  end

  describe "#resume! on an admin-frozen loop" do
    # Hosts have to distinguish "the operator must unfreeze this" (a 422) from a
    # real fault. Matching on the message text made that contract a string.
    it "raises a typed SolidLoop::FrozenLoopError" do
      loop_record = create(:solid_loop_loop, status: :paused, frozen_at: Time.current,
                                             agent_class_name: "TestAgent")

      expect { TestAgent.new(loop_record).resume! }
        .to raise_error(SolidLoop::FrozenLoopError, /Unfreeze in admin UI/)
    end

    it "remains a StandardError, so existing rescues keep working" do
      expect(SolidLoop::FrozenLoopError.ancestors).to include(StandardError)
    end
  end

  describe "#resume!(from:)" do
    def loop_in(status)
      create(:solid_loop_loop, status: status, agent_class_name: "TestAgent")
    end

    it "defaults to every resumable status, unchanged from before" do
      expect(SolidLoop::Loop::RESUMABLE_STATUSES).to contain_exactly("init", "paused", "failed", "completed")

      SolidLoop::Loop::RESUMABLE_STATUSES.each do |status|
        record = loop_in(status)
        expect(TestAgent.new(record).resume!).to be(true), "expected #{status} to resume by default"
      end
    end

    # The case that motivated this: a benchmark execution had already reported
    # its result, and a blanket resume appended a fresh turn to a settled run.
    it "declines a completed loop when the caller asks only for stalled ones" do
      record = loop_in(:completed)

      expect(TestAgent.new(record).resume!(from: %i[paused failed])).to be(false)
      expect(record.reload.status).to eq("completed")
    end

    it "still resumes the statuses that were asked for" do
      record = loop_in(:paused)

      expect(TestAgent.new(record).resume!(from: %i[paused failed])).to be(true)
      expect(record.reload.status).to eq("queued")
    end

    it "accepts strings as readily as symbols" do
      record = loop_in(:failed)

      expect(TestAgent.new(record).resume!(from: [ "failed" ])).to be(true)
    end

    # A status resume can never reach would otherwise no-op forever, so it is a
    # caller error rather than a silent narrowing.
    it "raises on a status that is not resumable at all" do
      record = loop_in(:paused)

      expect { TestAgent.new(record).resume!(from: %i[running]) }
        .to raise_error(ArgumentError, /running/)
      expect(record.reload.status).to eq("paused")
    end

    it "checks the freeze before anything else" do
      record = create(:solid_loop_loop, status: :paused, frozen_at: Time.current,
                                        agent_class_name: "TestAgent")

      expect { TestAgent.new(record).resume!(from: %i[paused]) }
        .to raise_error(SolidLoop::FrozenLoopError)
    end
  end
end
