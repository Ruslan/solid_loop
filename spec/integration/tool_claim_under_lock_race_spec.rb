require "rails_helper"

# The tool claim-under-lock race (docs/decisions/durable_attempt_lease.md): the
# normal per-tool lease claim must happen UNDER the loop lock after re-validating
# `running + execution_token`, in loop→tool_call order.
#
# The violation being fixed: the generation is validated by the `reload` at the
# top of ToolExecutionJob#perform, but the ToolCall lease was claimed
# INDEPENDENTLY afterward. A pause/resume that rotates G1→G2 and clears old leases
# BETWEEN those two points let a stale worker A install a FRESH lease on the
# ToolCall without re-checking the loop; the legitimate G2 job then could not
# claim until that stale lease expired — a full tool-TTL clean-resume delay
# (case 2 eventually repairs it, but only after the TTL).
#
# Fix: `claim_lease_under_loop_lock` re-validates the generation under the loop row
# lock and claims the lease in the SAME locked scope. A rotation that committed
# before the lock is seen here → the claim is a NO-OP (nil), so no stale lease is
# installed and the fresh G2 job claims immediately.
#
# Real distinct Postgres backends (pg_backend_pid) so the loop row lock genuinely
# contends; transactional fixtures off at CLASS scope.
RSpec.describe "Tool claim-under-lock race", type: :integration do
  self.use_transactional_tests = false

  include ActiveJob::TestHelper

  before { ActiveJob::Base.queue_adapter = :test }

  after do
    SolidLoop::ToolCall.delete_all
    SolidLoop::Message.delete_all
    SolidLoop::Event.delete_all
    SolidLoop::Loop.delete_all
    clear_enqueued_jobs
  end

  def build_tool_phase_loop(token:)
    loop_record = create(
      :solid_loop_loop,
      status: "running",
      execution_token: token,
      agent_class_name: "LeaseToolAgent",
      state: {}
    )
    loop_record.update_column(:lease_expires_at, nil)
    create(:solid_loop_message, loop: loop_record, role: "user", content: "go", status: "success")
    assistant = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "calling", status: "success")
    tool_call = create(:solid_loop_tool_call, message: assistant, function_name: "record_task",
                                              tool_call_id: "call_0", arguments: { "label" => "t0" }, is_success: nil)
    [ loop_record, tool_call ]
  end

  # The stale worker A carries G1 into the claim, but the loop was rotated to G2
  # (old leases cleared) BEFORE A reaches its under-lock claim. The under-lock
  # re-validation must reject A's claim → nil, installing NO lease.
  it "a stale-generation claim under the loop lock is a NO-OP (installs no lease)" do
    g1 = SecureRandom.uuid
    g2 = SecureRandom.uuid
    loop_record, tool_call = build_tool_phase_loop(token: g1)
    agent = loop_record.agent

    # A pause/resume committed: rotate to G2 and clear any old lease.
    loop_record.update!(execution_token: g2)
    tool_call.update!(lease_token: nil, leased_until: nil)

    job = SolidLoop::ToolExecutionJob.new
    backends = Concurrent::Array.new

    # Worker A still holds G1 when it reaches the under-lock claim.
    result = nil
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        backends << conn.select_value("SELECT pg_backend_pid()")
        result = job.send(:claim_lease_under_loop_lock, loop_record, tool_call, g1, agent)
      end
    end.join(10)

    # The stale claim was rejected under the loop lock — no lease installed.
    expect(result).to be_nil
    tool_call.reload
    expect(tool_call.lease_token).to be_nil
    expect(tool_call.leased_until).to be_nil
  end

  # After the stale worker no-ops, the legitimate G2 job claims IMMEDIATELY — the
  # ToolCall lease is free (no stale lease to wait out), so there is no tool-TTL
  # clean-resume delay.
  it "the fresh-generation job claims immediately after the stale no-op (no TTL delay)" do
    g1 = SecureRandom.uuid
    g2 = SecureRandom.uuid
    loop_record, tool_call = build_tool_phase_loop(token: g1)
    agent = loop_record.agent

    loop_record.update!(execution_token: g2)
    tool_call.update!(lease_token: nil, leased_until: nil)

    job = SolidLoop::ToolExecutionJob.new

    # Stale G1 claim → no-op.
    stale = job.send(:claim_lease_under_loop_lock, loop_record, tool_call, g1, agent)
    expect(stale).to be_nil

    # Fresh G2 claim → succeeds immediately (no stale lease occupies the row).
    fresh_token = job.send(:claim_lease_under_loop_lock, loop_record, tool_call, g2, agent)
    expect(fresh_token).to be_present

    tool_call.reload
    expect(tool_call.lease_token).to eq(fresh_token)
    expect(tool_call.leased_until).to be > Time.current
  end

  # Contention proof on distinct backends: the stale claim and the fresh claim run
  # on separate Postgres backends serialized by the loop row lock; the stale one
  # installs nothing and the fresh one owns the lease.
  it "stale (G1) and fresh (G2) claims on distinct backends → only the fresh installs a lease" do
    g1 = SecureRandom.uuid
    g2 = SecureRandom.uuid
    loop_record, tool_call = build_tool_phase_loop(token: g2) # already rotated to G2
    tool_call.update!(lease_token: nil, leased_until: nil)

    backends = Concurrent::Array.new
    results  = Concurrent::Hash.new
    barrier  = Concurrent::CyclicBarrier.new(2)

    stale_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        backends << conn.select_value("SELECT pg_backend_pid()")
        loop_for_thread = SolidLoop::Loop.find(loop_record.id)
        agent_for_thread = loop_for_thread.agent
        tc = SolidLoop::ToolCall.find(tool_call.id)
        barrier.wait
        results[:stale] = SolidLoop::ToolExecutionJob.new.send(
          :claim_lease_under_loop_lock, loop_for_thread, tc, g1, agent_for_thread
        )
      end
    end

    fresh_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        backends << conn.select_value("SELECT pg_backend_pid()")
        loop_for_thread = SolidLoop::Loop.find(loop_record.id)
        agent_for_thread = loop_for_thread.agent
        tc = SolidLoop::ToolCall.find(tool_call.id)
        barrier.wait
        results[:fresh] = SolidLoop::ToolExecutionJob.new.send(
          :claim_lease_under_loop_lock, loop_for_thread, tc, g2, agent_for_thread
        )
      end
    end

    [ stale_thread, fresh_thread ].each { |t| t.join(10) }

    expect(backends.uniq.size).to eq(2)            # genuinely distinct backends
    expect(results[:stale]).to be_nil               # stale G1 installed nothing
    expect(results[:fresh]).to be_present           # fresh G2 owns the lease

    tool_call.reload
    expect(tool_call.lease_token).to eq(results[:fresh])
  end
end
