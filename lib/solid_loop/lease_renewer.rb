# frozen_string_literal: true

module SolidLoop
  # A SINGLE per-process background service that renews ALL in-flight LLM-turn
  # leases from ONE dedicated DB connection
  # (docs/decisions/durable_attempt_lease.md).
  #
  # WHY a shared renewer (not a heartbeat-per-turn): the previous design spawned
  # one background thread PER in-flight turn, and each renew tick checked out its
  # own connection via `with_connection`. At full worker-pool occupancy — the
  # STANDARD Rails deployment shape, where the DB pool size == worker concurrency —
  # every pooled connection is held by a busy worker, so EVERY heartbeat blocks in
  # `with_connection` waiting for a connection that never frees. After
  # `checkout_timeout` each heartbeat treats pool exhaustion as a lost lease → the
  # turn yields uncommitted → the reaper requeues into the same saturated pool →
  # livelock. No generation could complete while saturated.
  #
  # The fix makes renewal O(1) in connections, independent of worker concurrency:
  # ONE renewer thread owns ONE dedicated connection (checked out for the process
  # lifetime, NOT returned to the shared pool between ticks) and batch-renews every
  # registered lease each tick. A `LlmCompletionJob` REGISTERS its
  # `(loop_id, execution_token, lease_duration)` on start and DEREGISTERS in
  # `ensure`; renewal never competes with workers for a connection again.
  #
  # Leak safety (does NOT depend on `ensure` running): every registration also
  # carries a HARD CEILING derived from the OWNING AGENT'S legal turn duration —
  # once it has been renewed for longer than `max_duration + config.lease_leak_grace`,
  # the renewer DROPS it and stops renewing. A leaked registration (a turn that
  # somehow skipped its `ensure`) therefore self-expires shortly after `max_duration`,
  # its lease lapses, and the reaper reclaims the loop — so a leaked registration can
  # never strand a loop forever. Crucially, a LEGITIMATE long turn is NEVER dropped:
  # the agent already caps a legal turn at `max_duration` (its own contract), so any
  # turn within that bound completes before the ceiling. (The earlier
  # `lease_duration × K` ceiling was WRONG: a healthy turn stays registered for its
  # whole life, so any legitimate stream longer than K lease-widths — e.g. a tiny
  # `read_timeout` with steady chunks — was dropped and reaper-reclaimed mid-flight,
  # and the replacement hit the same ceiling, so no long turn could ever complete.)
  #
  # Ownership safety is unchanged from the old per-turn heartbeat: each registered
  # lease is renewed with the SAME conditional UPDATE keyed on
  # `loop_id + execution_token`, gated by `lease_expires_at IS NOT NULL` so a
  # canonical commit that NULLed the lease (tool phase) is never resurrected. A
  # 0-row renew that is genuinely lost (rotated away / reclaimed) flips a per-
  # registration lost flag; a 0-row renew because the lease was legitimately
  # cleared to NULL is NOT a loss. The main path checks the per-registration flag
  # (`check!`) before any canonical write, exactly as before.
  #
  # Isolation & lifecycle: the renewer connection is checked out from the SHARED
  # pool ONCE (one extra long-lived connection for the whole process — size the
  # pool as `worker_concurrency + 1` so it never contends with a full worker set;
  # documented in the README) and released only when the renewer stops. Drawing
  # from the shared pool (rather than a separate one) keeps the renewer's view of
  # the data identical to the workers' — including under transactional test
  # fixtures, which tie every pooled connection to one test transaction. Each renew
  # runs inside the Rails executor so it participates in query-cache/reload/
  # connection management. The thread is lazily started on the first registration
  # and INTENTIONALLY runs for the whole process lifetime (there is nothing to tear
  # down between turns — registrations come and go, the one thread + one connection
  # persist). Its single connection is released back to the pool at process exit
  # when the thread unwinds. `stop!`/`reset_instance!` (used by tests to prove a
  # clean exit) are idempotent, join the thread, and let the held connection return
  # to the pool — no thread or connection is leaked (verified by the specs'
  # clean-exit / baseline-thread-count assertions).
  class LeaseRenewer
    # Never renew slower than this, even for a tiny ttl, so a pathologically small
    # lease does not spin the DB. Mirrors the old LeaseHeartbeat::MIN_INTERVAL.
    MIN_INTERVAL = 1.0

    # A single registered in-flight lease. `lost` is the exact per-turn signal the
    # old heartbeat exposed: set true iff a conditional renew for THIS registration
    # touched 0 rows AND the loop is no longer ours (rotated away / reclaimed). A
    # renew error also flips it (a dead renewer must never let a dead lease look
    # alive). It is a `Concurrent::AtomicBoolean` so the write (on the renewer
    # thread) and the read (on the main path) carry a proper memory barrier on
    # every Ruby engine, not only under MRI's GVL.
    #
    # `registered_at` stamps when this turn registered, used to enforce a HARD
    # CEILING (see `#ceiling_expired?`): a leaked registration (a job that never
    # deregistered) is dropped once it exceeds the OWNING AGENT'S OWN legal turn
    # bound — `max_duration + config.lease_leak_grace` — so its lease finally lapses
    # and the reaper reclaims the loop, and renewer liveness no longer depends on
    # `ensure` ever running.
    #
    # `max_duration` is the agent's already-enforced legal turn duration (see
    # `SolidLoop::Base#max_duration`, default 2h): a turn longer than that is
    # illegitimate BY THE AGENT'S OWN CONTRACT. Deriving the ceiling from it (not
    # from `lease_duration × K`) means a LEGITIMATE turn — bounded by `max_duration`
    # — always finishes before the ceiling and is NEVER dropped, while a genuine leak
    # still self-expires shortly after `max_duration`. (The old `lease_duration × K`
    # ceiling dropped healthy long turns too: an agent with a tiny `read_timeout` and
    # steady chunks streams healthily for far longer than K lease-widths.)
    Registration = Struct.new(:loop_id, :execution_token, :lease_duration, :max_duration, :registered_at, :lost, keyword_init: true) do
      def lost?
        lost.true?
      end

      def mark_lost!
        lost.make_true
      end
    end

    # Guards singleton creation AND teardown so two concurrent first-turns can never
    # construct DISTINCT renewers (BLOCKER — the class-var `||=` is not atomic: two
    # threads could both see `@instance == nil`, each `new` a renewer, each start a
    # thread and try to check out the one process-lifetime connection; whichever lost
    # the class-var assignment would be unreachable from `instance`/`reset_instance!`
    # yet keep its thread — and possibly the ONLY reserved connection — running
    # forever, reintroducing the livelock). All access to `@instance` goes through
    # this constant mutex; the actual `stop!` runs OUTSIDE the lock so we never hold
    # it across a thread join.
    MUTEX = Mutex.new

    class << self
      def instance
        MUTEX.synchronize { @instance ||= new }
      end

      # Reset the process singleton (tests only): stop the running renewer and drop
      # the memoized instance so the next registration starts a fresh one. Idempotent.
      # The swap-to-nil is atomic under MUTEX; the (blocking, thread-joining) `stop!`
      # runs OUTSIDE the lock so a concurrent `instance` never waits on a join.
      def reset_instance!
        inst = MUTEX.synchronize do
          taken = @instance
          @instance = nil
          taken
        end
        inst&.stop!
      end
    end

    def initialize(logger: nil)
      @logger        = logger || (defined?(Rails) ? Rails.logger : nil)
      @registrations = {} # key => Registration
      @mutex         = Mutex.new
      @wake          = Concurrent::Event.new
      @stopping      = Concurrent::AtomicBoolean.new(false)
      @thread        = nil
      @tick_interval = MIN_INTERVAL
    end

    # Register an in-flight LLM turn. Returns an opaque key used to query the
    # per-registration lost flag and to deregister. Starts the shared renewer
    # thread on first use. The cadence is driven by the SMALLEST registered lease
    # (~ttl/4), so a short-lived lease is still renewed in time.
    #
    # `max_duration` (the owning agent's already-enforced legal turn bound) sizes the
    # per-registration leak ceiling (`max_duration + config.lease_leak_grace`). A
    # legitimate turn — bounded by `max_duration` — always finishes before it; a
    # genuine leak self-expires shortly after. Defaults to `config.default_max_duration`
    # so an out-of-band caller that omits it still gets a bounded ceiling.
    def register(loop_id:, execution_token:, lease_duration:, max_duration: nil)
      key = [ loop_id, execution_token ]
      reg = Registration.new(
        loop_id: loop_id, execution_token: execution_token,
        lease_duration: lease_duration.to_f,
        max_duration: (max_duration || SolidLoop.config.default_max_duration).to_f,
        registered_at: Time.current,
        lost: Concurrent::AtomicBoolean.new(false)
      )
      @mutex.synchronize do
        @registrations[key] = reg
        recompute_interval
      end
      ensure_running
      @wake.set # renew promptly so a just-registered lease is refreshed without waiting a full tick
      key
    end

    # Deregister an in-flight turn (called from the job's `ensure`). Idempotent.
    def deregister(key)
      @mutex.synchronize do
        @registrations.delete(key)
        recompute_interval
      end
    end

    # True once a conditional renew for this registration touched 0 rows and the
    # lease is no longer ours. Thread-safe; readable from the main path between
    # chunks. Missing key (already deregistered / ceiling-dropped) reads as not-lost.
    def lost?(key)
      @mutex.synchronize { @registrations[key]&.lost? } || false
    end

    # Whether `key` is still actively registered (renewed each tick). Drops to
    # false on deregister OR once the hard ceiling drops a leaked registration.
    # Thread-safe; used by specs to assert the ceiling behavior.
    def registered?(key)
      @mutex.synchronize { @registrations.key?(key) }
    end

    # Idempotent. Stops the renewer thread, joins it, and releases the dedicated
    # connection. Called at process exit; also used by tests to prove a clean exit.
    def stop!
      @stopping.make_true
      @wake.set
      thread = nil
      @mutex.synchronize do
        thread   = @thread
        @thread  = nil
      end
      begin
        thread&.join
      rescue Exception => e # rubocop:disable Lint/RescueException
        @logger&.error("[SolidLoop] lease renewer died: #{e.class}: #{e.message}")
      end
      # The held connection is released back to the shared pool when the renewer
      # thread's `with_connection` block unwinds on stop — no connection leaks.
      nil
    end

    private

    def ensure_running
      return if @stopping.true?

      @mutex.synchronize do
        return if @thread&.alive?

        @stopping.make_false
        @thread = Thread.new do
          Thread.current.name = "solid-loop-lease-renewer"
          run_loop
        end
      end
    end

    # Recompute the tick cadence from the smallest registered lease (~ttl/4),
    # floored at MIN_INTERVAL. Caller holds @mutex.
    def recompute_interval
      smallest = @registrations.values.map(&:lease_duration).min
      @tick_interval = smallest ? [ smallest / 4.0, MIN_INTERVAL ].max : MIN_INTERVAL
    end

    def run_loop
      # ONE connection for the WHOLE renewer lifetime. Checked out ONCE here (not
      # per tick) and held until the renewer stops. This is the BLOCKER fix:
      # renewal's connection demand is now O(1) — a SINGLE checkout for ALL
      # in-flight leases — instead of O(worker_concurrency) (the old design's
      # one-thread-and-one-checkout-per-turn, which at full pool occupancy had
      # every heartbeat blocking in `with_connection` → treating pool exhaustion as
      # a lost lease → livelock). Because it is drawn from the SAME pool as the
      # workers, it correctly participates in transactional test fixtures (which
      # tie all pooled connections to one test transaction) and sees the same
      # committed data any worker does. Operators size the pool as
      # `worker_concurrency + 1` so this one long-lived connection never contends
      # with a full worker set (documented in the README durability section).
      SolidLoop::Loop.connection_pool.with_connection do
        until @stopping.true?
          interval = @mutex.synchronize { @tick_interval }
          # Wait up to one tick; a register/deregister/stop wakes us immediately.
          # Reset BEFORE the stop-check so a set that arrives during renew_all is
          # not lost: worst case an extra (harmless, idempotent) renew pass.
          @wake.wait(interval)
          @wake.reset
          break if @stopping.true?

          renew_all
        end
      end
    rescue StandardError => e
      # A renewer-thread death must NEVER let dead leases look alive: mark every
      # registered turn lost so each main path fails visibly.
      @logger&.error("[SolidLoop] lease renewer loop error: #{e.class}: #{e.message}")
      @mutex.synchronize { @registrations.each_value(&:mark_lost!) }
    end

    # Batch-renew every currently registered lease on the renewer's held
    # connection, inside the Rails executor. A snapshot of the registrations is
    # taken under the mutex so a concurrent register/deregister never mutates the
    # list mid-iteration; the lost flag is written back onto the live Registration
    # object (safe — a deregistered key's write is simply never read).
    def renew_all
      executor = defined?(Rails) ? Rails.application&.executor : nil
      if executor
        executor.wrap { renew_each }
      else
        renew_each
      end
    end

    def renew_each
      now = Time.current

      # HARD CEILING (finding-1 at this layer): drop any registration older than the
      # owning agent's legal turn bound (`max_duration + config.lease_leak_grace`)
      # even if it was never deregistered. A dropped registration is no longer
      # renewed, so its lease lapses and the reaper (case 1) reclaims the loop —
      # renewer liveness never depends on `ensure` running. The drop happens under the
      # mutex; the snapshot renewed below excludes the dropped entries. A LEGITIMATE
      # turn (bounded by its agent's `max_duration`) always finishes before the
      # ceiling, so it is never dropped.
      snapshot = @mutex.synchronize do
        leaked = @registrations.select { |_key, reg| ceiling_expired?(reg, now) }
        if leaked.any?
          leaked.each_key { |key| @registrations.delete(key) }
          recompute_interval
          @logger&.warn(
            "[SolidLoop] lease renewer dropped #{leaked.size} leaked registration(s) " \
            "past the renew ceiling (loops #{leaked.values.map(&:loop_id).inspect}); " \
            "their leases will lapse and be reaped."
          )
        end
        @registrations.values.dup
      end

      snapshot.each { |reg| renew_one(reg, now) }
    end

    # True once a registration has been renewed for longer than the owning agent's
    # OWN legal turn duration allows (`max_duration + config.lease_leak_grace`). Only
    # a LEAKED registration (never deregistered) can reach this — a legitimate turn is
    # bounded by `max_duration` and deregisters in its `ensure` far sooner.
    def ceiling_expired?(reg, now)
      ceiling = reg.max_duration + SolidLoop.config.lease_leak_grace
      (now - reg.registered_at) > ceiling
    end

    # One conditional renew for a single registration — byte-for-byte the same
    # ownership contract as the old per-turn heartbeat. Keyed on
    # loop_id + execution_token, gated by `lease_expires_at IS NOT NULL` so a NULLed
    # (tool-phase / ended) lease is never resurrected. A genuine 0-row loss flips
    # the per-registration lost flag.
    def renew_one(reg, now)
      rows = SolidLoop::Loop
        .where(id: reg.loop_id, status: "running", execution_token: reg.execution_token)
        .where.not(lease_expires_at: nil)
        .update_all(lease_expires_at: now + reg.lease_duration, updated_at: now)

      return if rows.positive?

      # 0 rows: distinguish "lost" (rotated away / reclaimed) from "already ended"
      # (our own commit NULLed the lease). Only the former is a loss. Re-check: still
      # running on our token ⇒ the 0-row renew was just the NULL-lease guard (a
      # normal end-of-turn), NOT a lost lease.
      still_ours = SolidLoop::Loop
        .where(id: reg.loop_id, status: "running", execution_token: reg.execution_token)
        .exists?
      reg.mark_lost! unless still_ours
    rescue StandardError => e
      # A per-lease renew error is treated as a loss for THAT turn only (the others
      # keep renewing). The main path will see the flag and fail visibly.
      @logger&.error("[SolidLoop] lease renew error for loop #{reg.loop_id}: #{e.class}: #{e.message}")
      reg.mark_lost!
    end
  end
end
