require "rails_helper"

# The heartbeat vs tool-phase commit (docs/decisions/durable_attempt_lease.md):
# the heartbeat must NOT resurrect a lease the canonical commit cleared. On the
# tool-call SUCCESS
# path ResponseParsing commits the loop still `running` + SAME execution_token but
# `lease_expires_at = NULL` ("tool phase, not an LLM turn"). A heartbeat renew
# firing in the window between that commit and `stop` would still match
# (running + our token) and re-populate the lease — falsely reclaiming a healthy
# tool phase (reaper case 2 skipped, then case 1 destroys it). Two defenses:
#   (1) the renew UPDATE has `WHERE lease_expires_at IS NOT NULL` — a NULLed lease
#       is never resurrected (belt);
#   (2) ResponseParsing stops the heartbeat BEFORE the commit — no renew can race
#       the clear (suspenders).
#
# Real threads on distinct Postgres backends → CLASS-scope non-transactional +
# distinct pg_backend_pid().
RSpec.describe "LLM lease heartbeat vs tool-phase commit", type: :integration do
  self.use_transactional_tests = false

  include ActiveJob::TestHelper

  let(:llm_url)   { "http://llm.local" }
  let(:api_token) { "test-token" }
  let(:llm)       { StreamingLlmEmulator.new(llm_url, api_token) }

  before do
    WebMock.disable_net_connect!
    ActiveJob::Base.queue_adapter = :test
    LeaseHeartbeatAgent.reset!
    llm
    @orig_margin = SolidLoop.config.lease_margin
    SolidLoop.config.lease_margin = 1
  end

  after do
    SolidLoop.config.lease_margin = @orig_margin
    LeaseHeartbeatAgent.reset!
    SolidLoop::ToolCall.delete_all
    SolidLoop::Message.delete_all
    SolidLoop::Event.delete_all
    SolidLoop::McpTool.delete_all
    SolidLoop::McpSession.delete_all
    SolidLoop::Loop.delete_all
    clear_enqueued_jobs
  end

  # ---------------------------------------------------------------------------
  # DETERMINISTIC interleaving (belt, Fix 1): a heartbeat is renewing a
  # running+leased loop. Simulate the tool-phase commit by clearing the lease to
  # NULL (still running, same token) WHILE the heartbeat keeps ticking. A renew
  # fires in this exact window — it must NOT resurrect the lease, and must NOT
  # flip the lost-lease flag (a NULL lease is a normal end-of-turn, not a loss).
  # The reaper (case 1) must then find nothing to reclaim.
  # ---------------------------------------------------------------------------
  it "a renew racing a tool-phase commit does not resurrect the NULLed lease (belt)" do
    token = SecureRandom.uuid
    loop_record = create(:solid_loop_loop, status: "running", execution_token: token,
                                           agent_class_name: "LeaseTestAgent")
    # Give it a real unresolved tool call so this is a genuine tool phase (and so
    # reaper case 3 — the zero-unresolved-tools repair — does not fire; we are
    # isolating the case-1 false-reclaim the resurrected lease would cause).
    create(:solid_loop_message, loop: loop_record, role: "user", content: "go", status: "success")
    assistant = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "calling", status: "success")
    create(:solid_loop_tool_call, message: assistant, function_name: "record_task",
                                  tool_call_id: "call_0", arguments: {}, is_success: nil)
    lease_duration = 2.0 # cadence ~0.5s
    loop_record.update_column(:lease_expires_at, Time.current + lease_duration)

    hb = SolidLoop::LeaseHeartbeat.new(
      loop_id: loop_record.id, execution_token: token, lease_duration: lease_duration
    )
    hb.start

    # Let at least one healthy renew happen (lease still non-NULL).
    sleep 0.7
    expect(SolidLoop::Loop.find(loop_record.id).lease_expires_at).to be_present

    # The tool-phase commit: still running + same token, but lease cleared.
    SolidLoop::Loop.where(id: loop_record.id).update_all(lease_expires_at: nil)

    # Let several renew cadences elapse in the commit→stop window.
    sleep 1.5

    # Belt: the NULLed lease was NOT resurrected.
    reloaded = SolidLoop::Loop.find(loop_record.id)
    expect(reloaded.lease_expires_at).to be_nil
    expect(reloaded.status).to eq("running")
    expect(reloaded.execution_token).to eq(token)

    # The heartbeat did NOT mistake a legitimately-cleared lease for a lost one.
    expect(hb.lost?).to be(false)

    hb.stop

    # The reaper (case 1) must not reclaim a healthy tool-phase loop.
    result = SolidLoop.reap!
    expect(result.requeued_dead_llm).to eq(0)
    reloaded = SolidLoop::Loop.find(loop_record.id)
    expect(reloaded.status).to eq("running")
    expect(reloaded.execution_token).to eq(token)
  end

  # ---------------------------------------------------------------------------
  # END-TO-END (suspenders, Fix 2): a REAL LLM turn that emits a tool call. After
  # LlmCompletionJob returns, the loop is `running` in tool phase with
  # lease_expires_at STILL NULL — the heartbeat (stopped before the commit) never
  # resurrected it — and the reaper does not reclaim it.
  # ---------------------------------------------------------------------------
  it "a real tool-emitting LLM turn ends running + lease NULL, and is not reclaimed (suspenders)" do
    llm.set_answer(/Do the task/, {
      role: "assistant",
      content: "",
      tool_calls: [ {
        id: "call_abc",
        type: "function",
        function: { name: "noop_tool", arguments: "{}" }
      } ]
    })

    loop_record = create(
      :solid_loop_loop,
      status: "queued",
      agent_class_name: "LeaseHeartbeatAgent",
      state: { "gate_at" => "none", "streaming" => true, "read_timeout" => 1,
               "base_url" => llm_url, "api_token" => api_token, "model" => "test-model" }
    )
    create(:solid_loop_message, loop: loop_record, role: "system", content: "You are a test agent.", status: "success")
    create(:solid_loop_message, loop: loop_record, role: "user", content: "Do the task", status: "success")

    SolidLoop::LlmCompletionJob.new.perform(loop_record.id)

    loop_record.reload
    # The LLM turn committed a tool call → tool phase: running, token intact,
    # lease NULL. If the heartbeat had raced the commit, lease would be non-NULL.
    expect(loop_record.status).to eq("running")
    expect(loop_record.execution_token).to be_present
    expect(loop_record.lease_expires_at).to be_nil
    expect(loop_record.unresolved_tool_calls.count).to eq(1)

    # No orphaned resurrection even after a brief settle (past several cadences).
    sleep 1.0
    expect(loop_record.reload.lease_expires_at).to be_nil

    # Reaper case 1 must NOT treat this healthy tool phase as a dead LLM turn.
    result = SolidLoop.reap!
    expect(result.requeued_dead_llm).to eq(0)
    loop_record.reload
    expect(loop_record.status).to eq("running")
    expect(loop_record.execution_token).to be_present
  end
end
