require "rails_helper"

# The process singleton `LeaseRenewer.instance`
# (docs/decisions/durable_attempt_lease.md) must be created ATOMICALLY. An
# unsynchronized `@instance ||= new` would let two concurrent first-turns each see
# `@instance == nil`, each construct a DISTINCT LeaseRenewer, each start a renewer
# thread and try to check out the one process-lifetime connection. Whichever lost
# the class-var assignment would become unreachable from `instance`/`reset_instance!`
# yet keep its thread — and possibly the ONLY reserved connection — running forever:
# the reachable singleton could then never renew → the livelock returns.
#
# The fix wraps creation AND the reset-to-nil swap in a class-level constant mutex
# (`LeaseRenewer::MUTEX`), with the blocking `stop!` (thread join) run OUTSIDE the
# lock. This spec forces N concurrent first accesses and asserts:
#   - every caller gets the SAME object id,
#   - exactly ONE renewer thread exists,
#   - exactly ONE extra DB connection is held by the renewer,
#   - reset_instance! cleanly stops that one instance (no leaked thread/connection).
#
# Real threads on distinct Postgres backends → CLASS-scope non-transactional +
# distinct pg_backend_pid().
RSpec.describe "LeaseRenewer singleton creation race", type: :integration do
  self.use_transactional_tests = false

  RENEWER_THREAD_NAME = "solid-loop-lease-renewer"

  before do
    WebMock.disable_net_connect!
    # Start from a clean process singleton so THIS spec forces the first access.
    SolidLoop::LeaseRenewer.reset_instance!
    # Grow the pool so N racing worker threads + the renewer each get a distinct
    # connection (else they'd serialize on one and the renewer couldn't take its own).
    @orig_pool_size = ActiveRecord::Base.connection_pool.size
    grow_pool_to(20)
  end

  after do
    SolidLoop::LeaseRenewer.reset_instance!
    SolidLoop::Message.delete_all
    SolidLoop::Loop.delete_all
    grow_pool_to(@orig_pool_size) if @orig_pool_size
  end

  def renewer_threads
    Thread.list.select { |t| t.alive? && t.name == RENEWER_THREAD_NAME }
  end

  # Connections currently CHECKED OUT (in use) in `pool`. The renewer holds exactly
  # ONE for its whole life; a lost distinct instance (the pre-fix race) would start a
  # SECOND renewer thread holding a SECOND dedicated connection. We measure the
  # in-use count with all spec worker threads joined (their `with_connection` blocks
  # released), so the only remaining long-lived checkout is the renewer's.
  def in_use_connection_count(pool)
    pool.connections.count(&:in_use?)
  end

  # Rebuild the primary pool at a new size so N racing worker threads plus the
  # renewer never contend for a single connection (mirrors the saturation spec).
  def grow_pool_to(size)
    cfg  = ActiveRecord::Base.connection_pool.db_config
    hash = cfg.configuration_hash.merge(pool: size)
    ActiveRecord::Base.establish_connection(hash)
  end

  def wait_until(timeout: 5.0, interval: 0.02)
    deadline = Time.current + timeout
    loop do
      return true if yield
      break if Time.current > deadline
      sleep interval
    end
    false
  end

  # Widen the singleton-creation window so the race is DETERMINISTICALLY exercised on
  # MRI: without a yield point inside `new`, the GVL makes `@instance ||= new`
  # effectively atomic and the racy (pre-fix) code would pass by luck. A short sleep
  # in `initialize` forces N concurrent constructors to interleave. This does NOT
  # change behavior — it only slows construction to expose ordering (a standard
  # concurrency-test technique). Under the FIX, MUTEX serializes `new` so exactly one
  # instance is ever constructed regardless of the sleep; under the racy `||=`, N
  # threads each construct a DISTINCT instance and each start a thread + connection.
  module SlowInit
    def initialize(...)
      sleep 0.05
      super
    end
  end

  it "hands every concurrent first caller the SAME instance, one thread, one extra connection" do
    SolidLoop::LeaseRenewer.prepend(SlowInit) unless SolidLoop::LeaseRenewer.ancestors.include?(SlowInit)

    n = 12
    expect(renewer_threads).to be_empty # clean baseline

    # A running leased loop each thread can register+renew — registering triggers
    # `ensure_running`, which starts the single renewer thread and (in run_loop)
    # checks out its ONE dedicated connection. Initial lease == renew duration (4s)
    # so a renew (lease = now + 4s, now advancing) soon exceeds the original expiry.
    lease_duration = 4.0
    token = SecureRandom.uuid
    loop_record = create(:solid_loop_loop, status: "running", execution_token: token,
                                           agent_class_name: "LeaseTestAgent")
    loop_record.update_column(:lease_expires_at, Time.current + lease_duration)

    pool = SolidLoop::Loop.connection_pool
    # Baseline in-use connections (this test thread's own, etc.). The renewer's one
    # dedicated checkout must be exactly +1 over this once all workers have released.
    base_in_use = in_use_connection_count(pool)

    ready    = Concurrent::CountDownLatch.new(n)
    release  = Concurrent::CountDownLatch.new(1)
    ids      = Concurrent::Array.new
    pids     = Concurrent::Array.new
    errors   = Concurrent::Array.new

    threads = Array.new(n) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          # Distinct-backend proof: each racing thread records its own pg_backend_pid.
          pids << conn.select_value("SELECT pg_backend_pid()")
          ready.count_down
          release.wait(5) # all threads block here, then race into `instance` at once
          inst = SolidLoop::LeaseRenewer.instance
          ids << inst.object_id
          # Also register, so the "winner" starts the renewer + its one connection;
          # a losing DISTINCT instance (pre-fix) would start a SECOND thread + checkout.
          inst.register(loop_id: loop_record.id, execution_token: token,
                        lease_duration: lease_duration, max_duration: 3600)
        end
      rescue StandardError => e
        errors << "#{e.class}: #{e.message}"
      end
    end

    ready.wait(5)
    release.count_down # fire the concurrent first access
    threads.each(&:join)

    expect(errors).to be_empty, errors.to_a.inspect

    # Real threads on DISTINCT Postgres backends (not a false-assurance single-conn
    # test): the racing threads used many distinct backend pids.
    expect(pids.uniq.size).to be > 1

    # Every caller got the SAME object.
    expect(ids.size).to eq(n)
    expect(ids.uniq.size).to eq(1), "distinct singletons observed: #{ids.uniq.size} (the race reintroduced)"

    # Exactly ONE renewer thread exists (a lost distinct instance would leave a 2nd).
    expect(wait_until { renewer_threads.size == 1 }).to be(true),
      "expected exactly 1 renewer thread, found #{renewer_threads.size}"
    expect(renewer_threads.size).to eq(1)

    # Exactly ONE extra connection is held (the renewer's single dedicated checkout).
    # Two would mean a lost distinct instance also started a thread + checkout — the
    # exact race tell. All worker threads have joined (their with_connection blocks
    # released), so the only remaining long-lived checkout is the renewer's.
    expect(wait_until { in_use_connection_count(pool) == base_in_use + 1 }).to be(true),
      "expected exactly 1 extra in-use connection, saw #{in_use_connection_count(pool) - base_in_use}"

    # The single renewer really renews: the lease advances past its original expiry.
    orig_expiry = SolidLoop::Loop.find(loop_record.id).lease_expires_at
    advanced = wait_until(timeout: 6.0) do
      SolidLoop::Loop.find(loop_record.id).lease_expires_at > orig_expiry
    end
    expect(advanced).to be(true)

    # reset_instance! cleanly stops the one instance: the renewer thread joins and its
    # dedicated connection returns to the pool (no leaked thread OR connection —
    # in-use count falls back to the baseline).
    SolidLoop::LeaseRenewer.reset_instance!
    expect(wait_until { renewer_threads.empty? }).to be(true),
      "renewer thread was not cleanly stopped by reset_instance!"
    expect(wait_until { in_use_connection_count(pool) <= base_in_use }).to be(true),
      "renewer connection was not released by reset_instance!"
  end

  it "reset_instance! is idempotent and safe with no running renewer" do
    expect { SolidLoop::LeaseRenewer.reset_instance! }.not_to raise_error
    expect { SolidLoop::LeaseRenewer.reset_instance! }.not_to raise_error
    expect(renewer_threads).to be_empty
  end
end
