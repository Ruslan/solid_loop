require "rails_helper"

# The tool canonical-write fence (docs/decisions/durable_attempt_lease.md): the
# tool canonical writes must be ROW-LOCKED, not merely `reload`-ed. `reload` is not
# a fence. The loop
# row lock is held across BOTH the both-token validation AND the canonical
# writes, so a pause/resume/stop (which takes only the loop lock) cannot slip
# between validation and the write. A stale/revoked worker writes NOTHING.
#
# These place the racing pause in the EXACT interleaving via a failpoint (not
# merely while the tool body blocks), on REAL threads on distinct Postgres
# backends — asserted via distinct pg_backend_pid().
RSpec.describe "Tool canonical write fence race", type: :integration do
  self.use_transactional_tests = false

  include ActiveJob::TestHelper

  before do
    ActiveJob::Base.queue_adapter = :test
    LeaseToolTools.reset!
    LeaseToolAgent.reset_failpoints!
  end

  after do
    LeaseToolTools.reset!
    LeaseToolAgent.reset_failpoints!
    SolidLoop::ToolCall.delete_all
    SolidLoop::Message.delete_all
    SolidLoop::Event.delete_all
    SolidLoop::McpTool.delete_all
    SolidLoop::McpSession.delete_all
    SolidLoop::Loop.delete_all
    clear_enqueued_jobs
  end

  def build_tool_phase_loop(token:)
    loop_record = create(
      :solid_loop_loop,
      status: "running",
      execution_token: token,
      agent_class_name: "LeaseToolAgent",
      state: { "install_write_failpoint" => true }
    )
    loop_record.update_column(:lease_expires_at, nil)
    create(:solid_loop_message, loop: loop_record, role: "user", content: "go", status: "success")
    assistant = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "calling", status: "success")
    tool_call = create(:solid_loop_tool_call, message: assistant, function_name: "record_task",
                                              tool_call_id: "call_0", arguments: { "label" => "t0" }, is_success: nil)
    [ loop_record, tool_call ]
  end

  # ---------------------------------------------------------------------------
  # The pause is committed FROM ANOTHER THREAD in the window between the tool
  # body finishing and the worker acquiring the loop lock to validate+write.
  # The worker then enters the locked validate→write, reads the rotated token,
  # and writes NOTHING: no executed_at, no result, no tool response message.
  # ---------------------------------------------------------------------------
  it "pause committed between validation-window and the canonical write → stale worker writes nothing" do
    token = SecureRandom.uuid
    loop_record, tool_call = build_tool_phase_loop(token: token)
    stable_key = tool_call.idempotency_key

    paused    = Concurrent::CountDownLatch.new(1)
    backends  = Concurrent::Array.new

    # Failpoint: fires after the tool body, BEFORE the worker takes the loop lock.
    # Commit a pause on a genuinely SEPARATE thread/backend right here (join it so
    # the pause is COMMITTED before the worker proceeds) — the precise interleaving.
    LeaseToolAgent::FAILPOINT[stable_key] = {
      before_lock_acquire: lambda do
        pauser = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |conn|
            backends << conn.select_value("SELECT pg_backend_pid()")
            SolidLoop::Loop.find(loop_record.id).agent.pause!
          end
        end
        pauser.join(10)
        paused.count_down
      end,
      after_validate_before_write: nil
    }

    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        backends << conn.select_value("SELECT pg_backend_pid()")
        SolidLoop::ToolExecutionJob.new.perform(tool_call.id, token)
      end
    end

    worker.join(10)
    expect(paused.wait(1)).to be(true)
    expect(backends.uniq.size).to eq(2) # genuinely distinct backends

    loop_record.reload
    expect(loop_record.status).to eq("paused")           # the pause won
    expect(loop_record.execution_token).to be_nil        # token rotated away

    tool_call.reload
    # The stale worker wrote NOTHING canonical.
    expect(tool_call.executed_at).to be_nil
    expect(tool_call.result).to be_nil
    expect(loop_record.messages.where(role: "tool", tool_call_id: tool_call.tool_call_id).count).to eq(0)
    # The side effect DID run once (at-least-once boundary) but was discarded.
    expect(LeaseToolTools.invocations_for(stable_key)).to eq(1)
  end

  # ---------------------------------------------------------------------------
  # Mutual-exclusion proof: a pause attempted from INSIDE the locked window
  # (after validation, before the write) BLOCKS on the loop row lock — it cannot
  # commit until the worker's transaction ends. This is what makes the "writes
  # nothing" outcome above impossible-to-tear: the loop lock (not a reload)
  # serializes the two. We assert the pause did NOT commit while the worker held
  # the lock, and the final state is internally consistent (worker owned the
  # loop at write time → its write is present; pause landed AFTER).
  # ---------------------------------------------------------------------------
  it "a pause racing the under-lock write is serialized by the loop row lock (no torn state)" do
    token = SecureRandom.uuid
    loop_record, tool_call = build_tool_phase_loop(token: token)
    stable_key = tool_call.idempotency_key

    inside_lock  = Concurrent::CountDownLatch.new(1)
    pause_thread = nil
    pause_committed_during_lock = Concurrent::AtomicBoolean.new(false)
    backends     = Concurrent::Array.new

    LeaseToolAgent::FAILPOINT[stable_key] = {
      before_lock_acquire: nil,
      after_validate_before_write: lambda do
        # We hold the loop lock here. Launch a pause on another backend; it must
        # BLOCK on the loop row lock and NOT commit until we release it.
        pause_thread = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |conn|
            backends << conn.select_value("SELECT pg_backend_pid()")
            SolidLoop::Loop.find(loop_record.id).agent.pause!
          end
        end
        inside_lock.count_down
        # Give the pause thread time to reach (and block on) the lock.
        sleep 0.5
        # If the loop is already paused at this point, the lock failed to
        # serialize — a torn state. Record it.
        pause_committed_during_lock.make_true if SolidLoop::Loop.where(id: loop_record.id, status: "paused").exists?
      end
    }

    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        backends << conn.select_value("SELECT pg_backend_pid()")
        SolidLoop::ToolExecutionJob.new.perform(tool_call.id, token)
      end
    end

    worker.join(10)
    pause_thread&.join(10)

    expect(backends.uniq.size).to eq(2)
    # The row lock serialized the pause: it could NOT commit while the worker held it.
    expect(pause_committed_during_lock.true?).to be(false)

    tool_call.reload
    loop_record.reload
    # Consistent outcome: the worker owned the loop at write time (pause was
    # blocked), so ToolExecution's executed_at checkpoint IS present. The pause
    # then committed AFTER ToolExecution released the lock but BEFORE
    # ResponseCreation ran, so the canonical RESPONSE message is fenced out (its
    # own loop-lock validation reads the rotated token). This is NOT a torn
    # state: executed_at set + no response = a dropped continuation the reaper's
    # case 2 / a resume recovers with the stable key. The invariant that holds is
    # "the loop lock serialized the pause" (asserted above) — never a pause that
    # slipped between validation and the executed_at write.
    expect(tool_call.executed_at).to be_present
    expect(loop_record.status).to eq("paused") # the pause committed after the worker's checkpoint
    expect(LeaseToolTools.invocations_for(stable_key)).to eq(1)
  end
end
