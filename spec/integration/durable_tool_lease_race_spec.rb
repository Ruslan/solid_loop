require "rails_helper"

# Concurrency scenarios for the durable tool lease
# (docs/decisions/durable_attempt_lease.md): the fence must hold under REAL
# contention, so these opt out of transactional fixtures at CLASS scope and run
# on distinct Postgres backends — asserted via distinct pg_backend_pid() so the
# test cannot silently become a false-assurance test.
RSpec.describe "Durable tool lease concurrency", type: :integration do
  # CLASS scope (a before(:each) flip is too late — Rails opens the fixture
  # transaction in before_setup).
  self.use_transactional_tests = false

  include ActiveJob::TestHelper

  before do
    ActiveJob::Base.queue_adapter = :test
    LeaseToolTools.reset!
  end

  after do
    LeaseToolTools.reset!
    SolidLoop::ToolCall.delete_all
    SolidLoop::Message.delete_all
    SolidLoop::Event.delete_all
    SolidLoop::McpTool.delete_all
    SolidLoop::McpSession.delete_all
    SolidLoop::Loop.delete_all
    clear_enqueued_jobs
  end

  def build_tool_phase_loop(token:, sequential: false, count: 1)
    loop_record = create(
      :solid_loop_loop,
      status: "running",
      execution_token: token,
      agent_class_name: "LeaseToolAgent",
      state: { "sequential_tool_calls" => sequential }
    )
    loop_record.update_column(:lease_expires_at, nil)
    create(:solid_loop_message, loop: loop_record, role: "user", content: "go", status: "success")
    assistant = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "calling", status: "success")
    tool_calls = count.times.map do |i|
      create(:solid_loop_tool_call, message: assistant, function_name: "record_task",
                                    tool_call_id: "call_#{i}", arguments: { "label" => "t#{i}" }, is_success: nil)
    end
    [ loop_record, tool_calls ]
  end

  # ---------------------------------------------------------------------------
  # (20) pause DURING a long tool call → the late worker's canonical write is
  #      fenced out; resume uses a fresh generation + the stable key.
  # ---------------------------------------------------------------------------
  it "pause during a long tool call fences the late canonical write; resume is clean (20)" do
    token = SecureRandom.uuid
    loop_record, (tool_call, *) = build_tool_phase_loop(token: token)
    stable_key = tool_call.idempotency_key

    tool_started  = Concurrent::CountDownLatch.new(1)
    release_tool  = Concurrent::CountDownLatch.new(1)
    backends      = Concurrent::Array.new

    # The tool blocks mid-body until released — a "long" tool call. Its side
    # effect (invocation count) is already recorded before it blocks.
    LeaseToolTools::GATE[stable_key] = lambda do
      tool_started.count_down
      release_tool.wait(5)
    end

    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        backends << conn.select_value("SELECT pg_backend_pid()")
        SolidLoop::ToolExecutionJob.new.perform(tool_call.id, token)
      end
    end

    tool_started.wait(5) # the tool has run its side effect and is now blocked

    # A concurrent pause rotates the generation token away (loop-level revoke).
    ActiveRecord::Base.connection_pool.with_connection do |conn|
      backends << conn.select_value("SELECT pg_backend_pid()")
      SolidLoop::Loop.find(loop_record.id).agent.pause!
    end

    release_tool.count_down # the long tool finishes and tries to write canonically
    worker.join(5)

    expect(backends.uniq.size).to eq(2) # genuinely distinct backends

    loop_record.reload
    expect(loop_record.status).to eq("paused")

    tool_call.reload
    # Finding 9: the late worker wrote NOTHING canonical — no executed_at, no
    # tool response message. Its side effect ran (at-least-once) but was discarded.
    expect(tool_call.executed_at).to be_nil
    expect(loop_record.messages.where(role: "tool", tool_call_id: tool_call.tool_call_id).count).to eq(0)
    expect(LeaseToolTools.invocations_for(stable_key)).to eq(1)

    # Resume: a fresh generation re-enqueues the call. Clear the gate so the
    # retry completes, and drain.
    LeaseToolTools::GATE.delete(stable_key)
    SolidLoop::Loop.find(loop_record.id).agent.resume!
    perform_enqueued_jobs

    loop_record.reload
    tool_call.reload
    expect(tool_call.executed_at).to be_present
    expect(tool_call.idempotency_key).to eq(stable_key)                         # stable across the resume
    expect(loop_record.messages.where(role: "tool", tool_call_id: tool_call.tool_call_id).count).to eq(1)
    expect(LeaseToolTools.invocations_for(stable_key)).to eq(2)                 # at-least-once (fenced + resumed)
  end

  # ---------------------------------------------------------------------------
  # (21) two parallel tools, one dies → the healthy sibling (live lease) is
  #      untouched and completes; the dead one is reaped (case 2); the next LLM
  #      turn runs only after BOTH canonical results exist.
  # ---------------------------------------------------------------------------
  it "two parallel tools, one dies → healthy sibling untouched, dead one reaped, LLM turn only after both (21)" do
    token = SecureRandom.uuid
    loop_record, (call_a, call_b) = build_tool_phase_loop(token: token, count: 2)

    # call_a: healthy — runs to completion normally.
    SolidLoop::ToolExecutionJob.new.perform(call_a.id, token)
    call_a.reload
    expect(call_a.executed_at).to be_present
    expect(loop_record.messages.where(role: "tool", tool_call_id: call_a.tool_call_id).count).to eq(1)

    # No LLM turn yet — call_b is still unresolved.
    expect(loop_record.reload.status).to eq("running")
    expect(enqueued_jobs.any? { |j| j[:job] == SolidLoop::LlmCompletionJob }).to be(false)

    # call_b: a dead worker claimed the lease but never executed (simulate the
    # crash by stamping an expired lease with no executed_at).
    call_b.update!(lease_token: SecureRandom.uuid, leased_until: 1.hour.ago)

    # Reaper case 2 reclaims ONLY the dead call_b (call_a is terminal → skipped;
    # call_a's live-vs-dead state does not matter, it is executed).
    result = SolidLoop.reap!
    expect(result.requeued_stalled_tools).to eq(1)

    perform_enqueued_jobs
    call_b.reload
    expect(call_b.executed_at).to be_present
    expect(loop_record.messages.where(role: "tool", tool_call_id: call_b.tool_call_id).count).to eq(1)

    # Now that BOTH results exist, the completion gate fired exactly one LLM turn.
    loop_record.reload
    expect(loop_record.status).to eq("queued")
    expect(SolidLoop::LlmCompletionJob).to have_been_enqueued.with(loop_record.id).exactly(:once)
  end

  # ---------------------------------------------------------------------------
  # (case-2 race) two reapers on one stalled tool_call → exactly one re-enqueue.
  # ---------------------------------------------------------------------------
  it "two reapers race one stalled tool_call → exactly one re-enqueue (case-2 race)" do
    token = SecureRandom.uuid
    _loop_record, (tool_call, *) = build_tool_phase_loop(token: token)
    # Dead worker: unexecuted, lease expired.
    tool_call.update!(lease_token: SecureRandom.uuid, leased_until: 1.hour.ago)

    backends = Concurrent::Array.new
    results  = Concurrent::Array.new
    barrier  = Concurrent::CyclicBarrier.new(2)

    threads = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          backends << conn.select_value("SELECT pg_backend_pid()")
          barrier.wait
          results << SolidLoop.reap!
        end
      end
    end
    threads.each(&:join)

    expect(backends.uniq.size).to eq(2)                       # genuinely distinct backends
    expect(results.sum(&:requeued_stalled_tools)).to eq(1)    # exactly one reaper acted

    enqueued = enqueued_jobs.select { |j| j[:job] == SolidLoop::ToolExecutionJob }
    expect(enqueued.size).to eq(1)
  end
end
