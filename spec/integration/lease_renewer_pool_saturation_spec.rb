require "rails_helper"

# Heartbeat renewal (docs/decisions/durable_attempt_lease.md) must be O(1) in DB
# connections and independent of worker concurrency.
#
# The livelock this guards against: a per-turn renewer thread PER in-flight
# turn, each renew tick checking out its OWN pool connection. At full worker-
# pool occupancy (pool size == worker concurrency, the standard Rails shape) all N
# connections are held by busy workers, so every heartbeat blocked in
# `with_connection` waiting for another connection; after `checkout_timeout` each
# treated pool exhaustion as a LOST lease → the turn yielded uncommitted → the
# reaper requeued into the same saturated pool → livelock. No generation could
# complete while saturated.
#
# The fix — a SINGLE shared LeaseRenewer renewing ALL registered leases from ONE
# long-lived connection checked out ONCE — makes renewal's connection demand O(1),
# not O(worker_concurrency). With N busy workers each pinning a connection, the
# renewer keeps ALL N leases alive from its single connection, so no turn is
# spuriously lost and every turn completes. The documented deployment shape is
# `pool = worker_concurrency + 1` (the +1 is this renewer connection). This spec
# drives N concurrent busy turns (each pinning a connection for its whole turn)
# and proves the single renewer keeps up.
#
# Real threads on distinct Postgres backends → CLASS-scope non-transactional +
# distinct pg_backend_pid() assertions.
RSpec.describe "Lease renewer under full worker-pool saturation", type: :integration do
  self.use_transactional_tests = false

  include ActiveJob::TestHelper

  let(:llm_url)   { "http://llm.local" }
  let(:api_token) { "test-token" }
  let(:llm)       { StreamingLlmEmulator.new(llm_url, api_token) }

  # N concurrent in-flight LLM turns. Each pins a connection for its whole turn,
  # so N == worker concurrency. Modelled at the default (5) pool concurrency.
  let(:worker_count) { 5 }

  before do
    WebMock.disable_net_connect!
    ActiveJob::Base.queue_adapter = :test
    LeaseHeartbeatAgent.reset!
    llm
    # Tiny lease so a gate-blocked worker outlives its ORIGINAL claim-time lease
    # within the budget: lease = read_timeout(1) + margin(1) = 2s, cadence ~0.5s.
    @orig_margin = SolidLoop.config.lease_margin
    SolidLoop.config.lease_margin = 1

    # Model the correct deployment pool shape: worker_concurrency (N pinned worker
    # connections) + 1 for the renewer + headroom for the spec's own observer/poll
    # connection. Grow the shared pool so N busy workers genuinely occupy N slots
    # WHILE the single renewer still gets its one connection.
    @orig_pool_size = ActiveRecord::Base.connection_pool.size
    grow_pool_to(worker_count + 3)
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
    grow_pool_to(@orig_pool_size) if @orig_pool_size
  end

  # Rebuild the primary connection pool at a new size. `db_config.pool` is derived
  # from the config hash, so we re-establish the connection with an overridden pool.
  def grow_pool_to(size)
    cfg = ActiveRecord::Base.connection_pool.db_config
    hash = cfg.configuration_hash.merge(pool: size)
    ActiveRecord::Base.establish_connection(hash)
  end

  def build_loop
    loop_record = create(
      :solid_loop_loop,
      status: "queued",
      agent_class_name: "LeaseHeartbeatAgent",
      state: { "gate_at" => "mid_stream", "streaming" => true, "read_timeout" => 1,
               "base_url" => llm_url, "api_token" => api_token, "model" => "test-model" }
    )
    create(:solid_loop_message, loop: loop_record, role: "system", content: "You are a test agent.", status: "success")
    create(:solid_loop_message, loop: loop_record, role: "user", content: "Do the task", status: "success")
    loop_record
  end

  # Each worker pins a shared-pool connection for the WHOLE turn (models a busy
  # worker occupying a worker slot), records its backend pid, and blocks
  # mid-stream on the gate.
  def run_worker(loop_id, backends)
    LeaseHeartbeatAgent.gate_for(loop_id)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        backends << conn.select_value("SELECT pg_backend_pid()")
        SolidLoop::LlmCompletionJob.new.perform(loop_id)
      end
    end
  end

  def wait_until(timeout: 8.0, interval: 0.05)
    deadline = Time.current + timeout
    loop do
      return true if yield
      break if Time.current > deadline
      sleep interval
    end
    false
  end

  it "renews every in-flight lease under N concurrent busy turns, none spuriously lost, all complete" do
    # One scripted answer per concurrent turn (the emulator consumes an answer per
    # matched request; N concurrent requests need N answers).
    worker_count.times { llm.set_answer(/Do the task/, { role: "assistant", content: "done" }) }

    loops    = Array.new(worker_count) { build_loop }
    backends = Concurrent::Array.new
    workers  = loops.map { |lr| run_worker(lr.id, backends) }

    # All N workers are now blocked mid-stream, each holding a shared connection.
    # The single renewer must keep every lease alive from its one connection.
    loops.each do |lr|
      expect(LeaseHeartbeatAgent::BLOCKED[lr.id].wait(10)).to be(true)
    end

    # Exactly ONE renewer thread exists for all N turns (O(1), not per-turn).
    expect(Thread.list.count { |t| t.name == "solid-loop-lease-renewer" }).to eq(1)

    # Snapshot each claim-time lease, then assert EVERY lease is renewed past it —
    # no turn starved on a connection even with N workers busy.
    claim_leases = loops.each_with_object({}) do |lr, h|
      h[lr.id] = SolidLoop::Loop.find(lr.id).lease_expires_at
    end
    claim_leases.each_value { |l| expect(l).to be_present }

    all_renewed = wait_until(timeout: 8.0) do
      loops.all? do |lr|
        cur = SolidLoop::Loop.find(lr.id).lease_expires_at
        cur && cur > claim_leases[lr.id] + 1.second
      end
    end
    expect(all_renewed).to be(true) # NO turn starved on a connection

    # A reaper running mid-flight must reclaim NONE of these healthy turns.
    result = SolidLoop.reap!
    expect(result.requeued_dead_llm).to eq(0)
    loops.each { |lr| expect(SolidLoop::Loop.find(lr.id).status).to eq("running") }

    # Release all workers; every turn must commit (no livelock).
    loops.each { |lr| LeaseHeartbeatAgent::RELEASE[lr.id].count_down }
    workers.each { |w| w.join(15) }

    # The N workers used N distinct backends (genuinely concurrent/busy).
    expect(backends.uniq.size).to eq(worker_count)

    loops.each do |lr|
      lr.reload
      expect(lr.status).to eq("completed")               # completed despite concurrency
      expect(lr.lease_expires_at).to be_nil              # cleared on canonical commit
      expect(lr.messages.where(role: "assistant", status: "success", is_hidden: false).count).to eq(1)
    end
  end

  it "leaves no renewer thread or connection alive after all turns finish (clean exit)" do
    # One scripted answer per concurrent turn (the emulator consumes an answer per
    # matched request; N concurrent requests need N answers).
    worker_count.times { llm.set_answer(/Do the task/, { role: "assistant", content: "done" }) }

    baseline_threads = Thread.list.select { |t| t.name == "solid-loop-lease-renewer" }.size
    loops    = Array.new(worker_count) { build_loop }
    backends = Concurrent::Array.new
    workers  = loops.map { |lr| run_worker(lr.id, backends) }
    loops.each { |lr| expect(LeaseHeartbeatAgent::BLOCKED[lr.id].wait(10)).to be(true) }

    # The single shared renewer thread is alive while turns are registered.
    expect(Thread.list.any? { |t| t.name == "solid-loop-lease-renewer" }).to be(true)

    loops.each { |lr| LeaseHeartbeatAgent::RELEASE[lr.id].count_down }
    workers.each { |w| w.join(15) }

    # The shared renewer thread is process-scoped by design; reset_instance! (also
    # run by the global after-hook) tears it down. Assert it leaves nothing behind.
    SolidLoop::LeaseRenewer.reset_instance!
    expect(wait_until(timeout: 5.0) do
      Thread.list.none? { |t| t.name == "solid-loop-lease-renewer" }
    end).to be(true)

    # No renewer thread leaked (back to baseline).
    expect(Thread.list.count { |t| t.name == "solid-loop-lease-renewer" }).to eq(baseline_threads)
  end
end
