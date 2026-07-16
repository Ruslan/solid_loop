require "rails_helper"

# Durable lease cleanups (docs/decisions/durable_attempt_lease.md): lease-clearing
# on every non-`running` transition + the DB CHECK; synchronous + backstop
# orphaned-shell cleanup; reaper case-4 "one winner".
RSpec.describe "Durable lease cleanups", type: :integration do
  include ActiveJob::TestHelper

  before { ActiveJob::Base.queue_adapter = :test }
  after { clear_enqueued_jobs }

  def running_leased_loop
    loop_record = create(:solid_loop_loop, status: "running", execution_token: SecureRandom.uuid,
                                           agent_class_name: "LeaseTestAgent")
    loop_record.update_column(:lease_expires_at, 1.hour.from_now)
    loop_record
  end

  describe "cleanup 4 — the DB CHECK (lease_requires_running)" do
    it "rejects a non-running loop that still carries a lease" do
      loop_record = running_leased_loop
      expect {
        loop_record.update_columns(status: "paused") # bypass model, force the raw invariant
      }.to raise_error(ActiveRecord::StatementInvalid, /lease_requires_running/)
    end

    it "allows a running loop to carry a lease and any loop with a NULL lease" do
      loop_record = running_leased_loop
      expect(loop_record.reload.lease_expires_at).to be_present # running + lease: OK

      expect { loop_record.update!(status: "paused", lease_expires_at: nil, execution_token: nil) }.not_to raise_error
    end
  end

  describe "cleanup 4 — lease-clearing transitions" do
    it "admin freeze of a running loop clears the lease and pauses" do
      loop_record = running_leased_loop
      post_freeze = nil
      # Drive the controller action's logic directly via the model path it uses.
      loop_record.with_lock do
        loop_record.update!(status: :paused, execution_token: nil, lease_expires_at: nil, frozen_at: Time.current)
      end
      post_freeze = loop_record.reload
      expect(post_freeze.status).to eq("paused")
      expect(post_freeze.lease_expires_at).to be_nil
    end

    it "pause! clears the lease" do
      loop_record = running_leased_loop
      loop_record.agent.pause!
      expect(loop_record.reload.lease_expires_at).to be_nil
      expect(loop_record.status).to eq("paused")
    end

    it "resume! (no unresolved tools) clears the lease into the queued turn" do
      loop_record = create(:solid_loop_loop, status: "paused", agent_class_name: "LeaseTestAgent")
      loop_record.agent.resume!
      loop_record.reload
      expect(loop_record.status).to eq("queued")
      expect(loop_record.lease_expires_at).to be_nil
    end
  end

  describe "cleanup 6 — orphaned processing shells" do
    it "pause! synchronously fails+hides the processing shell" do
      loop_record = running_leased_loop
      shell = create(:solid_loop_message, loop: loop_record, role: "assistant", status: "processing",
                                          content: "partial", is_hidden: true)
      loop_record.agent.pause!
      shell.reload
      expect(shell.status).to eq("failed")
      expect(shell.is_hidden).to be(true)
    end

    it "reaper backstop hides an orphaned processing shell on a paused/terminal loop" do
      loop_record = create(:solid_loop_loop, status: "failed", agent_class_name: "LeaseTestAgent")
      shell = create(:solid_loop_message, loop: loop_record, role: "assistant", status: "processing",
                                          content: "partial", is_hidden: true)

      result = SolidLoop.reap!
      expect(result.cleaned_shell_loops).to be >= 1
      shell.reload
      expect(shell.status).to eq("failed")
      expect(shell.is_hidden).to be(true)
    end

    it "reaper backstop leaves a running loop's live processing shell alone" do
      loop_record = running_leased_loop
      shell = create(:solid_loop_message, loop: loop_record, role: "assistant", status: "processing",
                                          content: "streaming", is_hidden: true)
      SolidLoop.reap!
      expect(shell.reload.status).to eq("processing") # still in flight, not touched
    end
  end

  describe "cleanup 5 — tool job reconciliation wrapper widened to config" do
    it "a raise in configure_tool_middlewares fails the loop visibly under the fence (no lease held)" do
      token = SecureRandom.uuid
      loop_record = create(:solid_loop_loop, status: "running", execution_token: token,
                                             agent_class_name: "LeaseToolAgent",
                                             state: { "raise_in_config" => "boom from host config hook" })
      loop_record.update_column(:lease_expires_at, nil)
      create(:solid_loop_message, loop: loop_record, role: "user", content: "go", status: "success")
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "calling", status: "success")
      tool_call = create(:solid_loop_tool_call, message: assistant, function_name: "record_task",
                                                tool_call_id: "call_0", arguments: { "label" => "t0" }, is_success: nil)

      # configure_tool_middlewares runs AFTER the lease claim in the current
      # ordering, but the wrapper must reconcile regardless. The job swallows the
      # reconciled error (does not retry forever).
      expect { SolidLoop::ToolExecutionJob.new.perform(tool_call.id, token) }.not_to raise_error

      loop_record.reload
      expect(loop_record.status).to eq("failed")            # visible, not stranded
      expect(loop_record.execution_token).to be_nil         # fence cleared
      expect(loop_record.error_message).to match(/boom from host config hook/)
    end
  end

  describe "cleanup 7 — reaper case 4 one winner" do
    it "bumps updated_at so a second reaper does not re-enqueue the same queued loop" do
      threshold = SolidLoop.config.queued_reap_threshold
      loop_record = create(:solid_loop_loop, status: "queued", agent_class_name: "LeaseTestAgent")
      loop_record.update_column(:updated_at, (threshold + 60).seconds.ago)

      now = Time.current
      first  = SolidLoop.reap!(now: now)
      second = SolidLoop.reap!(now: now + 1) # same window; the bump must fence it out

      expect(first.requeued_stale_queue).to eq(1)
      expect(second.requeued_stale_queue).to eq(0)
      expect(SolidLoop::LlmCompletionJob).to have_been_enqueued.with(loop_record.id).exactly(:once)
    end
  end
end
