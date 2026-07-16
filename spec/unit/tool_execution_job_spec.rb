require "rails_helper"

RSpec.describe SolidLoop::ToolExecutionJob do
  include ActiveJob::TestHelper

  around do |example|
    old = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    example.run
    ActiveJob::Base.queue_adapter = old
  end

  let(:execution_token) { SecureRandom.uuid }
  let(:loop_record) do
    create(:solid_loop_loop, status: "running", execution_token: execution_token, agent_class_name: "TestAgent")
  end
  let(:message) { create(:solid_loop_message, loop: loop_record, role: "assistant") }
  let(:tool_call) do
    create(:solid_loop_tool_call, message: message, function_name: "missing", is_success: nil)
  end

  before do
    allow(SolidLoop::McpSessionInitializer).to receive(:call)
  end

  it "executes when the generation token matches" do
    described_class.new.perform(tool_call.id, execution_token)

    expect(tool_call.reload.executed_at).to be_present
  end

  it "does nothing for a stale generation token" do
    described_class.new.perform(tool_call.id, "stale-token")

    expect(tool_call.reload.executed_at).to be_nil
  end

  it "does nothing while the loop is paused" do
    loop_record.update!(status: "paused", execution_token: nil)

    described_class.new.perform(tool_call.id, execution_token)

    expect(tool_call.reload.executed_at).to be_nil
  end

  it "does not let a legacy job join a tokenized generation" do
    described_class.new.perform(tool_call.id)

    expect(tool_call.reload.executed_at).to be_nil
  end

  it "fails closed for a tokenless job even when the loop has no token" do
    # The `running_requires_token` invariant means a tokenless loop cannot be
    # `running`; a loop with no token is one that has left its generation
    # (queued/paused/terminal). Either way a tokenless job must fail closed.
    loop_record.update!(status: "queued", execution_token: nil)

    described_class.new.perform(tool_call.id)

    expect(tool_call.reload.executed_at).to be_nil
  end

  it "executes a later call directly in parallel mode (no ordering guard)" do
    first_call = tool_call
    later_call = create(:solid_loop_tool_call, message: message, function_name: "later", is_success: nil)

    described_class.new.perform(later_call.id, execution_token)

    expect(later_call.reload.executed_at).to be_present
    expect(first_call.reload.executed_at).to be_nil
  end

  context "when a different live per-tool lease already holds the call (claim no-op)" do
    it "logs a diagnostic warning and no-ops without executing" do
      # Simulate the stranded strand: a host-side paused→running resume re-enqueued
      # this job WITHOUT revoking the gated tool_call's still-live lease (unlike
      # SolidLoop::Base#resume!, which NULLs it). The self-claim CAS then matches
      # zero rows and the job silently returns. This diagnostic makes that no-op observable.
      other_token = SecureRandom.uuid
      leased_until = 5.minutes.from_now
      tool_call.update!(lease_token: other_token, leased_until: leased_until)

      expect(Rails.logger).to receive(:warn).with(
        a_string_matching(/tool lease claim lost/)
          .and(a_string_including("tool_call_id=#{tool_call.id}"))
          .and(a_string_including("loop_id=#{loop_record.id}"))
          .and(a_string_including("lease_token=#{other_token.inspect}"))
      )

      described_class.new.perform(tool_call.id, execution_token)

      # No behaviour change: the call stays unexecuted and the foreign lease is intact.
      expect(tool_call.reload.executed_at).to be_nil
      expect(tool_call.lease_token).to eq(other_token)
    end
  end

  context "when the agent opts into sequential tool calls" do
    let(:loop_record) do
      create(:solid_loop_loop, status: "running", execution_token: execution_token,
                               agent_class_name: "TestAgent", state: { "sequential_tool_calls" => true })
    end

    it "does not execute a later call before the first unresolved call and redispatches the head" do
      first_call = tool_call
      later_call = create(:solid_loop_tool_call, message: message, function_name: "later", is_success: nil)

      expect {
        described_class.new.perform(later_call.id, execution_token)
      }.to have_enqueued_job(described_class).with(first_call.id, execution_token).exactly(:once)

      expect(first_call.reload.executed_at).to be_nil
      expect(later_call.reload.executed_at).to be_nil
    end

    it "keeps model order even when the out-of-order job is retried through its redispatch" do
      first_call = tool_call
      later_call = create(:solid_loop_tool_call, message: message, function_name: "later", is_success: nil)

      # The stray job for the later call no-ops but re-enqueues the head;
      # draining the queue self-heals the order and finishes the turn.
      described_class.new.perform(later_call.id, execution_token)
      while enqueued_jobs.any? { |job| job[:job] == described_class }
        perform_enqueued_jobs(only: described_class)
      end

      expect(first_call.reload.executed_at).to be_present
      expect(later_call.reload.executed_at).to be_present
      first_response = first_call.response_message
      later_response = later_call.response_message
      expect(first_response.id).to be < later_response.id
    end

    it "executes the first unresolved call in model order" do
      first_call = tool_call
      create(:solid_loop_tool_call, message: message, function_name: "later", is_success: nil)

      described_class.new.perform(first_call.id, execution_token)

      expect(first_call.reload.executed_at).to be_present
    end
  end
end
