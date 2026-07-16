require "rails_helper"

# The TOOL path of the durable lease + reaper design
# (docs/decisions/durable_attempt_lease.md): the per-tool_call
# lease, reaper case 2 (tool reclaim), the BOTH-token fence on the canonical tool
# completion write, and the stable-key-across-reclaim guarantee.
#
# Hard-kill technique mirrors the LLM path: LeaseToolAgent injects a failpoint that
# raises SimulatedHardCrash (< Exception, NOT StandardError), so no DB
# reconciliation runs — exactly like a real process kill. The spec then runs the
# REAL SolidLoop.reap! (case 2) to reclaim.
RSpec.describe "Durable tool lease + reaper (tool path)", type: :integration do
  include ActiveJob::TestHelper

  before do
    WebMock.disable_net_connect!
    ActiveJob::Base.queue_adapter = :test
    LeaseToolTools.reset!
  end

  after { clear_enqueued_jobs }

  # A `running` loop in TOOL PHASE (lease_expires_at NULL) with one assistant
  # message carrying `count` unresolved tool calls wired to LeaseToolAgent.
  def build_tool_phase_loop(token:, crash_at: nil, sequential: false, count: 1)
    loop_record = create(
      :solid_loop_loop,
      status: "running",
      execution_token: token,
      agent_class_name: "LeaseToolAgent",
      state: { "tool_crash_at" => crash_at, "sequential_tool_calls" => sequential }.compact
    )
    loop_record.update_column(:lease_expires_at, nil)
    create(:solid_loop_message, loop: loop_record, role: "user", content: "go", status: "success")
    assistant = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "calling", status: "success")
    tool_calls = count.times.map do |i|
      create(:solid_loop_tool_call, message: assistant, function_name: "record_task",
                                    tool_call_id: "call_#{i}", arguments: { "label" => "t#{i}" }, is_success: nil)
    end
    [ loop_record, assistant, tool_calls ]
  end

  def run_tool_job(tool_call_id, token, reaper_lease = nil)
    SolidLoop::ToolExecutionJob.new.perform(tool_call_id, token, reaper_lease)
  end

  # ---------------------------------------------------------------------------
  # (16) kill after tool claim, pre-invocation → reaper case 2 re-invokes once
  # ---------------------------------------------------------------------------
  it "kill after claim (pre-invocation) → case 2 re-invokes once, one canonical result (16)" do
    token = SecureRandom.uuid
    loop_record, _assistant, (tool_call, *) = build_tool_phase_loop(token: token, crash_at: "pre_invocation")

    expect { run_tool_job(tool_call.id, token) }.to raise_error(LeaseToolAgent::SimulatedHardCrash)

    tool_call.reload
    expect(tool_call.executed_at).to be_nil          # claimed but not executed
    expect(tool_call.lease_token).to be_present       # lease held by the dead worker
    expect(LeaseToolTools.invocations_for(tool_call.idempotency_key)).to eq(0)

    # A LIVE lease → the reaper must NOT touch it yet.
    expect(SolidLoop.reap!.requeued_stalled_tools).to eq(0)

    # Expire the dead worker's lease; reaper case 2 re-enqueues exactly once.
    tool_call.update_column(:leased_until, 1.hour.ago)
    result = SolidLoop.reap!
    expect(result.requeued_stalled_tools).to eq(1)

    # Retry against a clean (non-crashing) config: clear the crash failpoint.
    loop_record.update!(state: loop_record.state.merge("tool_crash_at" => nil))
    perform_enqueued_jobs

    tool_call.reload
    expect(tool_call.executed_at).to be_present
    expect(tool_call.lease_token).to be_nil
    expect(LeaseToolTools.invocations_for(tool_call.idempotency_key)).to eq(1)
    responses = loop_record.messages.where(role: "tool", tool_call_id: tool_call.tool_call_id)
    expect(responses.count).to eq(1)
  end

  # ---------------------------------------------------------------------------
  # (17) kill after the side effect but before executed_at → two invocations but
  #      exactly ONE canonical result; the stable key is identical across both.
  # ---------------------------------------------------------------------------
  it "kill after side effect, before executed_at → two invocations, one canonical result, same stable key (17)" do
    token = SecureRandom.uuid
    loop_record, _assistant, (tool_call, *) = build_tool_phase_loop(token: token)
    stable_key = tool_call.idempotency_key

    # Install a gate that raises a hard crash the FIRST time the tool body runs,
    # AFTER it recorded its side effect (invocation count already bumped).
    seen = Concurrent::AtomicFixnum.new(0)
    LeaseToolTools::GATE[stable_key] = lambda do
      raise LeaseToolAgent::SimulatedHardCrash, "crash after side effect" if seen.increment == 1
    end

    expect { run_tool_job(tool_call.id, token) }.to raise_error(LeaseToolAgent::SimulatedHardCrash)

    tool_call.reload
    expect(tool_call.executed_at).to be_nil                                   # died before checkpoint
    expect(LeaseToolTools.invocations_for(stable_key)).to eq(1)               # side effect ran once

    # Reclaim: expire the lease, run case 2, retry. The second invocation runs
    # the side effect AGAIN (at-least-once) — but the SAME stable key.
    tool_call.update_column(:leased_until, 1.hour.ago)
    expect(SolidLoop.reap!.requeued_stalled_tools).to eq(1)
    perform_enqueued_jobs

    tool_call.reload
    expect(tool_call.executed_at).to be_present
    expect(LeaseToolTools.invocations_for(stable_key)).to eq(2)               # at-least-once side effect
    # Exactly ONE canonical ToolCall/result and one tool response message.
    expect(loop_record.messages.where(role: "tool", tool_call_id: tool_call.tool_call_id).count).to eq(1)
    # The idempotency key is unchanged across the reclaim (stable across epochs).
    expect(tool_call.reload.idempotency_key).to eq(stable_key)
  end

  # ---------------------------------------------------------------------------
  # (18) kill after result computed + executed_at, before the canonical
  #      continuation commit → retry does not re-invoke twice-canonically; one
  #      continuation.
  # ---------------------------------------------------------------------------
  it "kill after executed_at, before continuation → retry re-invokes no side effect, one continuation (18)" do
    token = SecureRandom.uuid
    loop_record, _assistant, (tool_call, *) = build_tool_phase_loop(token: token, crash_at: "after_executed_at")
    stable_key = tool_call.idempotency_key

    expect { run_tool_job(tool_call.id, token) }.to raise_error(LeaseToolAgent::SimulatedHardCrash)

    tool_call.reload
    expect(tool_call.executed_at).to be_present                # checkpoint committed
    expect(tool_call.lease_token).to be_nil                    # cleared at the checkpoint
    expect(LeaseToolTools.invocations_for(stable_key)).to eq(1)
    # The continuation never committed — no tool response message yet.
    expect(loop_record.messages.where(role: "tool", tool_call_id: tool_call.tool_call_id).count).to eq(0)

    # Reclaim + retry against a clean agent. executed_at already set → the tool
    # body is NOT re-invoked; only the continuation is completed.
    loop_record.update!(state: loop_record.state.merge("tool_crash_at" => nil))
    result = SolidLoop.reap!
    expect(result.requeued_stalled_tools).to eq(1)
    perform_enqueued_jobs

    expect(LeaseToolTools.invocations_for(stable_key)).to eq(1)  # NOT re-invoked
    expect(loop_record.messages.where(role: "tool", tool_call_id: tool_call.tool_call_id).count).to eq(1)
  end

  # ---------------------------------------------------------------------------
  # (sequential case 2) a sequential agent has only the HEAD in flight — case 2
  #      reclaims ONLY the head; reclaiming a non-head would stamp a live lease
  #      that stalls the head's later chain-enqueue.
  # ---------------------------------------------------------------------------
  it "sequential agent: case 2 reclaims only the head unresolved call, then the turn completes (sequential)" do
    token = SecureRandom.uuid
    loop_record, _assistant, tool_calls = build_tool_phase_loop(token: token, sequential: true, count: 2)
    head, tail = tool_calls
    # The head is a dead worker (unexecuted, expired lease); the tail has no lease
    # yet (never dispatched — sequential runs one at a time).
    head.update!(lease_token: SecureRandom.uuid, leased_until: 1.hour.ago)

    result = SolidLoop.reap!
    # Only ONE re-enqueue (the head) even though BOTH are unresolved.
    expect(result.requeued_stalled_tools).to eq(1)
    enqueued = enqueued_jobs.select { |j| j[:job] == SolidLoop::ToolExecutionJob }
    expect(enqueued.size).to eq(1)
    expect(enqueued.first[:args].first).to eq(head.id)
    # The tail was NOT lease-stamped (so the head's chain-enqueue can claim it).
    expect(tail.reload.lease_token).to be_nil

    # Drain the whole sequential chain: head runs, chains the tail (enqueued
    # mid-perform), the tail runs. `perform_enqueued_jobs` snapshots the queue,
    # so loop until the tool queue is empty.
    while enqueued_jobs.any? { |j| j[:job] == SolidLoop::ToolExecutionJob }
      perform_enqueued_jobs(only: SolidLoop::ToolExecutionJob)
    end
    expect(head.reload.executed_at).to be_present
    expect(tail.reload.executed_at).to be_present
    expect(loop_record.messages.where(role: "tool").count).to eq(2)
    expect(loop_record.reload.status).to eq("queued")
    expect(SolidLoop::LlmCompletionJob).to have_been_enqueued.with(loop_record.id).exactly(:once)
  end

  # ---------------------------------------------------------------------------
  # (case-2 negative) a LIVE-leased tool is never reclaimed; case 3 does not fire
  #      on a loop that still has unresolved tools.
  # ---------------------------------------------------------------------------
  it "never reclaims a live-leased tool and case 3 does not fire on an unresolved-tools loop" do
    token = SecureRandom.uuid
    loop_record, _assistant, (tool_call, *) = build_tool_phase_loop(token: token)
    # A healthy in-flight tool: claimed with a lease far in the future.
    tool_call.update!(lease_token: SecureRandom.uuid, leased_until: 1.hour.from_now)

    result = SolidLoop.reap!
    expect(result.requeued_stalled_tools).to eq(0)   # live lease untouched (case 2)
    expect(result.repaired_gaps).to eq(0)            # NOT case 3 (unresolved tools present)

    loop_record.reload
    expect(loop_record.status).to eq("running")
    expect(loop_record.execution_token).to eq(token)
    expect(enqueued_jobs).to be_empty
  end

  # ---------------------------------------------------------------------------
  # (HIGH) an HTTP MCP tool whose configured client `timeout:` EXCEEDS
  #        `default_tool_timeout` still gets a lease that OUTLIVES its own client
  #        timeout, so a healthy long-running tool is NEVER falsely reclaimed by
  #        case 2. The invariant holds BY CONSTRUCTION (per-call derivation).
  # ---------------------------------------------------------------------------
  it "derives a tool lease that outlives an operator-set HTTP timeout above default_tool_timeout (HIGH)" do
    # default_tool_timeout is 600; advertise a 1200s HTTP client timeout.
    token = SecureRandom.uuid
    loop_record = create(
      :solid_loop_loop, status: "running", execution_token: token,
      agent_class_name: "LeaseToolAgent", state: { "http_tool_timeout" => 1200 }
    )
    loop_record.update_column(:lease_expires_at, nil)
    create(:solid_loop_message, loop: loop_record, role: "user", content: "go", status: "success")
    assistant = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "calling", status: "success")
    tool_call = create(:solid_loop_tool_call, message: assistant, function_name: "record_task",
                                              tool_call_id: "call_0", arguments: {}, is_success: nil)

    agent = loop_record.agent
    duration = SolidLoop.config.tool_lease_duration(agent)
    # max(600, 1200) + 60 margin = 1260 — strictly outlives the 1200s client.
    expect(duration).to eq(1260)
    expect(duration).to be > 1200

    # Stamp a healthy in-flight lease at that derived duration.
    now = Time.current
    tool_call.update!(lease_token: SecureRandom.uuid, leased_until: now + duration)

    # Advance the clock PAST default_tool_timeout (600s) but BEFORE the lease
    # expires (1260s): a naive `default_tool_timeout`-only lease would have been
    # reclaimed here; the per-call derivation must NOT reclaim the healthy tool.
    result = SolidLoop.reap!(now: now + 800.seconds)
    expect(result.requeued_stalled_tools).to eq(0)
    expect(enqueued_jobs).to be_empty
    expect(tool_call.reload.executed_at).to be_nil # still in flight, untouched
  end
end
