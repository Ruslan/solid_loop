require "rails_helper"

# The tool-write failure path (docs/decisions/durable_attempt_lease.md):
# a stale reclaimed tool worker must NOT fail the CURRENT owner's loop.
#
# The interleaving:
#   1. Worker A runs under loop generation G and per-tool lease LA.
#   2. LA expires while A is still alive (allowed for an in-process tool that runs
#      longer than default_tool_timeout).
#   3. Reaper case 2 CAS-claims the SAME ToolCall as LB and enqueues worker B; the
#      loop generation stays G (siblings are unfenced).
#   4. A returns late with (a) a graceful error or (b) a non-graceful StandardError.
#   5. A's failure handler must see the ROTATED lease and NO-OP — it must NOT
#      terminalize loop G (that would clear the token and kill worker B).
#
# Both tool failure reconcilers now route through the ONE shared
# `SolidLoop::ToolFailureReconciler`, which does the BOTH-token ownership gate
# ITSELF under the loop→tool_call row locks (NOT via `transition_status`'s block,
# which cannot abort the loop write) and only fails the loop when BOTH
# `loop.execution_token == mine` AND `tool_call.lease_held_by?(mine)` validate.
#
# Real threads on distinct Postgres backends (asserted via pg_backend_pid) so the
# loop→tool_call row locks genuinely contend; transactional fixtures off at CLASS
# scope so threads land on distinct backends.
RSpec.describe "Tool failure reconcile race", type: :integration do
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

  # A `running` tool-phase loop (lease_expires_at NULL) wired to LeaseToolAgent
  # with the write failpoint installer, so a spec can inject a hook that raises the
  # chosen error class at :before_lock_acquire (after the tool body, before the
  # loop lock) — where worker A "returns late with an error".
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

  # Drive worker A end-to-end with a failpoint that, AFTER A's tool body ran and
  # BEFORE A takes the loop lock, (1) rotates the ToolCall's per-tool lease to a
  # fresh LB on a SEPARATE backend (simulating reaper case 2 reclaim + worker B's
  # claim, generation G untouched), then (2) raises `error` so A enters its
  # failure reconciler with a STALE lease token (LA) against a row now holding LB.
  def run_worker_a_with_rotated_lease(loop_record, tool_call, token, error)
    stable_key = tool_call.idempotency_key
    lb         = SecureRandom.uuid
    backends   = Concurrent::Array.new

    LeaseToolAgent::FAILPOINT[stable_key] = {
      before_lock_acquire: lambda do
        # Reaper case 2 + worker B: CAS the ToolCall onto a fresh live lease LB on
        # its OWN backend. The loop generation stays G (execution_token unchanged).
        rotator = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |conn|
            backends << conn.select_value("SELECT pg_backend_pid()")
            SolidLoop::ToolCall
              .where(id: tool_call.id)
              .update_all(lease_token: lb, leased_until: 1.hour.from_now, updated_at: Time.current)
          end
        end
        rotator.join(10)
        raise error
      end,
      after_validate_before_write: nil
    }

    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        backends << conn.select_value("SELECT pg_backend_pid()")
        # A holds LA — the lease it self-claimed at dispatch. It errors under it.
        SolidLoop::ToolExecutionJob.new.perform(tool_call.id, token)
      end
    end
    worker.join(10)

    { backends: backends, lb: lb }
  end

  # ---------------------------------------------------------------------------
  # BLOCKER (a) — GRACEFUL error (McpError → ErrorHandling#handle_exception).
  # ---------------------------------------------------------------------------
  it "graceful error under a ROTATED lease does NOT fail loop G or kill worker B" do
    token = SecureRandom.uuid
    loop_record, tool_call = build_tool_phase_loop(token: token)

    out = run_worker_a_with_rotated_lease(
      loop_record, tool_call, token,
      SolidLoop::McpError.new("graceful tool failure")
    )

    expect(out[:backends].uniq.size).to eq(2) # genuinely distinct backends

    loop_record.reload
    # The loop is NOT failed and its token is NOT cleared — G still owns it, so
    # worker B (holding LB) is not killed.
    expect(loop_record.status).to eq("running")
    expect(loop_record.execution_token).to eq(token)

    tool_call.reload
    # The stale worker A wrote NOTHING: worker B's lease LB is intact, no failure
    # mark, no executed_at.
    expect(tool_call.lease_token).to eq(out[:lb])
    expect(tool_call.executed_at).to be_nil
    expect(tool_call.is_success).to be_nil
    expect(tool_call.error_message).to be_nil
  end

  # ---------------------------------------------------------------------------
  # BLOCKER (b) — NON-GRACEFUL StandardError (escapes to ToolExecutionJob's
  # reconcile_failure!).
  # ---------------------------------------------------------------------------
  it "non-graceful StandardError under a ROTATED lease does NOT fail loop G or kill worker B" do
    token = SecureRandom.uuid
    loop_record, tool_call = build_tool_phase_loop(token: token)

    out = run_worker_a_with_rotated_lease(
      loop_record, tool_call, token,
      RuntimeError.new("non-graceful tool failure")
    )

    expect(out[:backends].uniq.size).to eq(2)

    loop_record.reload
    expect(loop_record.status).to eq("running")
    expect(loop_record.execution_token).to eq(token)

    tool_call.reload
    expect(tool_call.lease_token).to eq(out[:lb])
    expect(tool_call.executed_at).to be_nil
    expect(tool_call.is_success).to be_nil
    expect(tool_call.error_message).to be_nil
  end

  # ---------------------------------------------------------------------------
  # POSITIVE case — a genuine post-claim error while A STILL holds its lease:
  # the loop fails, the token is cleared, and the ToolCall is marked failed +
  # its lease released. (Proves the gate does not over-fence away real failures.)
  # ---------------------------------------------------------------------------
  it "post-claim error while A still holds its lease → loop fails and ToolCall is marked failed" do
    token = SecureRandom.uuid
    loop_record, tool_call = build_tool_phase_loop(token: token)
    stable_key = tool_call.idempotency_key

    # No rotation — A holds its real lease when it raises a non-graceful error.
    LeaseToolAgent::FAILPOINT[stable_key] = {
      before_lock_acquire: lambda { raise RuntimeError, "genuine post-claim failure" },
      after_validate_before_write: nil
    }

    SolidLoop::ToolExecutionJob.new.perform(tool_call.id, token)

    loop_record.reload
    expect(loop_record.status).to eq("failed")
    expect(loop_record.execution_token).to be_nil
    expect(loop_record.lease_expires_at).to be_nil
    expect(loop_record.error_message).to include("genuine post-claim failure")

    tool_call.reload
    expect(tool_call.is_success).to be(false)
    expect(tool_call.error_message).to include("genuine post-claim failure")
    expect(tool_call.lease_token).to be_nil
    expect(tool_call.leased_until).to be_nil
    expect(tool_call.executed_at).to be_nil
  end

  # ---------------------------------------------------------------------------
  # POSITIVE case (graceful) — a genuine McpError while A STILL holds its lease
  # goes through ErrorHandling#handle_exception and fails the loop the same way.
  # ---------------------------------------------------------------------------
  it "graceful error while A still holds its lease → loop fails via ErrorHandling" do
    token = SecureRandom.uuid
    loop_record, tool_call = build_tool_phase_loop(token: token)
    stable_key = tool_call.idempotency_key

    LeaseToolAgent::FAILPOINT[stable_key] = {
      before_lock_acquire: lambda { raise SolidLoop::McpError, "genuine graceful failure" },
      after_validate_before_write: nil
    }

    SolidLoop::ToolExecutionJob.new.perform(tool_call.id, token)

    loop_record.reload
    expect(loop_record.status).to eq("failed")
    expect(loop_record.execution_token).to be_nil

    tool_call.reload
    expect(tool_call.is_success).to be(false)
    expect(tool_call.lease_token).to be_nil
    expect(tool_call.error_message).to include("genuine graceful failure")
  end
end
