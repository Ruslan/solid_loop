require "rails_helper"

# The renewer leak ceiling (docs/decisions/durable_attempt_lease.md): the ceiling
# is tied to the OWNING AGENT'S legal turn bound (`max_duration + config.lease_leak_grace`),
# not `lease_duration × K`. Two properties must hold:
#
#   1. A HEALTHY long turn whose stream duration exceeds a `lease × K` ceiling but
#      is within the agent's `max_duration` keeps renewing and is NOT reclaimed. (A
#      `lease × K` ceiling would drop such turns mid-flight; the replacement would
#      hit the same ceiling → no long turn could ever complete.)
#   2. A LEAKED registration (never deregistered) past `max_duration + grace` is
#      dropped, its lease lapses, and the reaper reclaims it — a genuine leak still
#      self-expires in bounded time, so renewer liveness never depends on `ensure`.
#
# Real threads on distinct Postgres backends → CLASS-scope non-transactional +
# distinct pg_backend_pid().
RSpec.describe "Lease renewer leak ceiling tied to max_duration", type: :integration do
  self.use_transactional_tests = false

  include ActiveJob::TestHelper

  before do
    WebMock.disable_net_connect!
    ActiveJob::Base.queue_adapter = :test
    @orig_grace = SolidLoop.config.lease_leak_grace
  end

  after do
    SolidLoop.config.lease_leak_grace = @orig_grace
    SolidLoop::LeaseRenewer.reset_instance!
    SolidLoop::ToolCall.delete_all
    SolidLoop::Message.delete_all
    SolidLoop::Event.delete_all
    SolidLoop::Loop.delete_all
    clear_enqueued_jobs
  end

  def running_leased_loop(lease_duration)
    token = SecureRandom.uuid
    loop_record = create(:solid_loop_loop, status: "running", execution_token: token,
                                           agent_class_name: "LeaseTestAgent")
    loop_record.update_column(:lease_expires_at, Time.current + lease_duration)
    create(:solid_loop_message, loop: loop_record, role: "assistant", content: "partial",
                                status: "processing", is_hidden: true)
    [ loop_record, token ]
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

  # Prove the harness gives real threads DISTINCT Postgres backends (not a single
  # shared connection that would make cross-thread renewal a false-assurance test):
  # a separate observer thread checks out its own pool connection and its
  # pg_backend_pid() must differ from THIS test thread's. `use_transactional_tests`
  # is off at class scope specifically so this holds.
  def assert_distinct_backends!
    main_pid = SolidLoop::Loop.connection.select_value("SELECT pg_backend_pid()")
    other_pid = nil
    t = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        other_pid = conn.select_value("SELECT pg_backend_pid()")
      end
    end
    t.join
    expect(main_pid).to be_present
    expect(other_pid).to be_present
    expect(other_pid).not_to eq(main_pid)
  end

  it "does NOT drop a HEALTHY long turn that far exceeds its OLD lease×K ceiling but is within max_duration" do
    # The turn's lease is SMALL relative to how long the turn streams — exactly the
    # shape the old `lease_duration × K` ceiling broke on. Here the OLD ceiling would
    # have been lease × K; with a 6s lease and, say, K as low as 1 that is ~6s, and
    # even at the shipped default K=20 a legitimately long turn (a small read_timeout
    # with steady chunks) blows past K lease-widths. We keep the lease comfortably in
    # the future (6s, cadence ~1.5s) so a live turn is never reaper-eligible, and run
    # well past 1 lease-width. The NEW ceiling is max_duration (+ grace) = ~1h, so the
    # turn keeps renewing regardless of how many lease-widths elapse.
    lease_duration = 6.0  # cadence ~1.5s; a live turn's lease is always seconds ahead
    max_duration   = 3600 # legal turn bound: 1h — far beyond the observation window
    SolidLoop.config.lease_leak_grace = 300

    loop_record, token = running_leased_loop(lease_duration)
    renewer = SolidLoop::LeaseRenewer.instance
    assert_distinct_backends!

    key = renewer.register(loop_id: loop_record.id, execution_token: token,
                           lease_duration: lease_duration, max_duration: max_duration)

    orig_expiry = SolidLoop::Loop.find(loop_record.id).lease_expires_at

    # Observe across several cadences (~9s > 1 lease-width). A healthy turn with a
    # small lease relative to its runtime is precisely what the OLD lease×K ceiling
    # dropped; here it must stay registered AND its lease must keep advancing.
    sleep 9.0
    expect(renewer.registered?(key)).to be(true), "healthy long turn was wrongly dropped (lease×K ceiling regression)"
    cur_expiry = SolidLoop::Loop.find(loop_record.id).lease_expires_at
    expect(cur_expiry).to be > orig_expiry

    # A reaper mid-flight must NOT reclaim this healthy, actively-renewed turn. The
    # renewer keeps the lease ~seconds in the future, so it is never case-1 eligible.
    result = SolidLoop.reap!
    expect(result.requeued_dead_llm).to eq(0)
    expect(SolidLoop::Loop.find(loop_record.id).status).to eq("running")

    renewer.deregister(key)
  end

  it "drops a LEAKED registration past max_duration + grace; its lease lapses and the reaper reclaims it" do
    # A leaked turn with a tiny max_duration + tiny grace so the ceiling elapses
    # within a few seconds, deterministically.
    lease_duration = 2.0 # cadence ~0.5s
    max_duration   = 1   # legal turn bound: 1s
    SolidLoop.config.lease_leak_grace = 1 # ceiling = max_duration + grace = ~2s after register

    loop_record, token = running_leased_loop(lease_duration)
    renewer = SolidLoop::LeaseRenewer.instance

    # Register and NEVER deregister — models the leaked turn.
    key = renewer.register(loop_id: loop_record.id, execution_token: token,
                           lease_duration: lease_duration, max_duration: max_duration)

    # Before the ceiling: the registration is live and the lease is being renewed
    # past its original expiry (proves the renewer IS keeping it alive normally).
    orig_expiry = SolidLoop::Loop.find(loop_record.id).lease_expires_at
    renewed = wait_until(timeout: 3.0) do
      cur = SolidLoop::Loop.find(loop_record.id).lease_expires_at
      cur && cur > orig_expiry
    end
    expect(renewed).to be(true)

    # Past the ceiling (elapsed since register > max_duration + grace): the renewer
    # must DROP the leaked registration and stop renewing.
    dropped = wait_until(timeout: 8.0) { !renewer.registered?(key) }
    expect(dropped).to be(true)

    # With renewal stopped, the lease is no longer advanced → it lapses. Capture the
    # frozen expiry, then confirm no further renew moves it.
    frozen_expiry = SolidLoop::Loop.find(loop_record.id).lease_expires_at
    sleep 1.5 # several cadences: a still-renewing renewer would have advanced it
    expect(SolidLoop::Loop.find(loop_record.id).lease_expires_at).to eq(frozen_expiry)

    # Force the lease into the past (equivalent to waiting the residual real time)
    # and run the REAL reaper: case 1 must reclaim the now-orphaned loop, which was
    # IMPOSSIBLE while the leaked registration was being renewed forever.
    SolidLoop::Loop.where(id: loop_record.id).update_all(lease_expires_at: 1.hour.ago)
    result = SolidLoop.reap!

    expect(result.requeued_dead_llm).to eq(1)
    loop_record.reload
    expect(loop_record.status).to eq("queued")        # handed back for a fresh turn
    expect(loop_record.execution_token).to be_nil     # token rotated away
    expect(loop_record.lease_expires_at).to be_nil
    expect(SolidLoop::LlmCompletionJob).to have_been_enqueued.with(loop_record.id)
  end
end
