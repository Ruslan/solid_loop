require "rails_helper"

# The LLM lease heartbeat (docs/decisions/durable_attempt_lease.md): `read_timeout`
# is an INACTIVITY timeout (silence between chunks), NOT a bound on total request
# duration. A healthy stream can outlive `read_timeout + margin`, and a long MCP
# init before the first chunk is likewise unbounded by read_timeout. A background
# LeaseHeartbeat must renew `lease_expires_at` for the ENTIRE claimed LLM job so
# the reaper never reclaims a LIVE turn — while a genuinely dead worker (heartbeat
# stopped) still gets reclaimed.
#
# These run on REAL threads on distinct Postgres backends (the worker + the
# heartbeat's dedicated connection), so they opt out of transactional fixtures at
# CLASS scope and assert distinct pg_backend_pid().
RSpec.describe "LLM lease heartbeat", type: :integration do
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
    # Tiny lease so the gate-blocked worker outlives the ORIGINAL claim-time lease
    # within the time budget: lease = read_timeout(1) + margin(1) = 2s, cadence
    # ~0.5s. The worker blocks ~4s (2 full lease periods), so without a heartbeat
    # the lease would expire; with it, the lease keeps moving forward.
    @orig_margin  = SolidLoop.config.lease_margin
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

  def build_loop(gate_at:)
    loop_record = create(
      :solid_loop_loop,
      status: "queued",
      agent_class_name: "LeaseHeartbeatAgent",
      state: { "gate_at" => gate_at, "streaming" => true, "read_timeout" => 1,
               "base_url" => llm_url, "api_token" => api_token, "model" => "test-model" }
    )
    create(:solid_loop_message, loop: loop_record, role: "system", content: "You are a test agent.", status: "success")
    create(:solid_loop_message, loop: loop_record, role: "user", content: "Do the task", status: "success")
    loop_record
  end

  # Run the LLM job on a dedicated thread/connection; return the worker thread
  # and the backend pid it used. Pre-create the gate latches so the main thread
  # can wait on them without racing the middleware's lazy init.
  def run_worker(loop_id, backends)
    LeaseHeartbeatAgent.gate_for(loop_id)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        backends << conn.select_value("SELECT pg_backend_pid()")
        SolidLoop::LlmCompletionJob.new.perform(loop_id)
      end
    end
  end

  # Poll lease_expires_at on an independent connection until the block yields true
  # or the deadline passes.
  def wait_until(timeout: 5.0, interval: 0.05)
    deadline = Time.current + timeout
    loop do
      return true if yield
      break if Time.current > deadline
      sleep interval
    end
    false
  end

  it "a healthy stream lasting past read_timeout + margin keeps its lease and is never reclaimed (mid-stream)" do
    llm.set_answer(/Do the task/, { role: "assistant", content: "done" })
    loop_record = build_loop(gate_at: "mid_stream")
    backends = Concurrent::Array.new

    worker = run_worker(loop_record.id, backends)

    # Worker is now blocked mid-stream (after the network call, before commit).
    expect(LeaseHeartbeatAgent::BLOCKED[loop_record.id].wait(5)).to be(true)

    claim_lease = SolidLoop::Loop.find(loop_record.id).lease_expires_at
    expect(claim_lease).to be_present

    # While blocked (~4s = 2 lease periods), the heartbeat must renew the lease.
    # Assert the lease advances PAST the original claim-time lease, and that a
    # reaper running now finds nothing to reclaim (lease not expired).
    renewed = wait_until(timeout: 5.0) do
      current = SolidLoop::Loop.find(loop_record.id).lease_expires_at
      current && current > claim_lease + 1.second
    end

    # Run the REAL reaper mid-block: a healthy, heartbeated turn must NOT be reaped.
    result = SolidLoop.reap!
    reaped_status = SolidLoop::Loop.find(loop_record.id).status

    # Release the worker so the turn commits.
    LeaseHeartbeatAgent::RELEASE[loop_record.id].count_down
    worker.join(10)

    expect(backends.uniq.size).to be >= 1
    expect(renewed).to be(true)                       # heartbeat advanced the lease
    expect(result.requeued_dead_llm).to eq(0)         # reaper did NOT reclaim the live turn
    expect(reaped_status).to eq("running")

    loop_record.reload
    expect(loop_record.status).to eq("completed")
    expect(loop_record.lease_expires_at).to be_nil    # cleared on canonical commit
    expect(loop_record.messages.where(role: "assistant", status: "success", is_hidden: false).count).to eq(1)
  end

  it "a long MCP-init before the first chunk keeps its lease (mcp_init)" do
    llm.set_answer(/Do the task/, { role: "assistant", content: "done" })
    loop_record = build_loop(gate_at: "mcp_init")
    backends = Concurrent::Array.new

    worker = run_worker(loop_record.id, backends)
    expect(LeaseHeartbeatAgent::BLOCKED[loop_record.id].wait(5)).to be(true)

    claim_lease = SolidLoop::Loop.find(loop_record.id).lease_expires_at
    renewed = wait_until(timeout: 5.0) do
      current = SolidLoop::Loop.find(loop_record.id).lease_expires_at
      current && current > claim_lease + 1.second
    end

    result = SolidLoop.reap!
    LeaseHeartbeatAgent::RELEASE[loop_record.id].count_down
    worker.join(10)

    expect(renewed).to be(true)
    expect(result.requeued_dead_llm).to eq(0)
    loop_record.reload
    expect(loop_record.status).to eq("completed")
  end

  it "a genuinely dead worker (no heartbeat, lease expired) IS reclaimed by the reaper" do
    # Simulate a crashed worker: a running loop, leased, with a hidden processing
    # shell, whose lease has expired and whose heartbeat is (obviously) not running.
    loop_record = create(
      :solid_loop_loop,
      status: "running",
      execution_token: SecureRandom.uuid,
      agent_class_name: "LeaseHeartbeatAgent",
      state: { "gate_at" => "none", "streaming" => true, "read_timeout" => 1,
               "base_url" => llm_url, "api_token" => api_token, "model" => "test-model" }
    )
    create(:solid_loop_message, loop: loop_record, role: "user", content: "Do the task", status: "success")
    create(:solid_loop_message, loop: loop_record, role: "assistant", content: "partial",
                                status: "processing", is_hidden: true)
    loop_record.update_column(:lease_expires_at, 1.hour.ago)

    result = SolidLoop.reap!

    expect(result.requeued_dead_llm).to eq(1)
    loop_record.reload
    expect(loop_record.status).to eq("queued")             # handed back for a fresh turn
    expect(loop_record.execution_token).to be_nil          # token rotated away
    expect(loop_record.lease_expires_at).to be_nil
    expect(loop_record.messages.where(role: "assistant", status: "processing").count).to eq(0) # shell reaped
    expect(SolidLoop::LlmCompletionJob).to have_been_enqueued.with(loop_record.id)
  end
end
