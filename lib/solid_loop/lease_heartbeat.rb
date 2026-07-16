# frozen_string_literal: true

module SolidLoop
  # A thin per-turn HANDLE over the process-wide {SolidLoop::LeaseRenewer}
  # (docs/decisions/durable_attempt_lease.md). It preserves the
  # exact public surface the LLM path relies on (`run`, `start`, `stop`, `lost?`,
  # `check!`) so callers (`LlmCompletionJob`, `ResponseParsing`) are unchanged.
  #
  # WHY it no longer owns a thread/connection: the old design spawned ONE renewer
  # thread per in-flight turn and each renew tick checked out its own pool
  # connection. At full worker-pool occupancy (pool size == worker concurrency, the
  # standard Rails shape) every connection is held by a busy worker, so every
  # heartbeat blocked in `with_connection` and — after `checkout_timeout` — treated
  # pool exhaustion as a lost lease, yielding healthy turns → the reaper requeued
  # them into the same saturated pool → LIVELOCK. Renewal is now O(1) in
  # connections: the shared `LeaseRenewer` renews ALL registered leases from ONE
  # dedicated connection, so a per-turn renew never competes with workers again.
  #
  # This handle registers the turn on `start` and deregisters on `stop`. The
  # ownership contract is UNCHANGED and now lives in the renewer: each renew is a
  # conditional UPDATE keyed on `loop_id + execution_token`, gated by
  # `lease_expires_at IS NOT NULL` (never resurrects a NULLed tool-phase lease); a
  # genuine 0-row loss (rotated away / reclaimed) flips a per-registration lost
  # flag; the main path checks `lost?`/`check!` before any canonical write; `stop`
  # deregisters BEFORE the canonical commit and again in `ensure`.
  class LeaseHeartbeat
    # Kept for source/back-compat; the cadence now lives in the renewer.
    MIN_INTERVAL = SolidLoop::LeaseRenewer::MIN_INTERVAL

    def self.run(loop_id:, execution_token:, lease_duration:, max_duration: nil, logger: nil)
      hb = new(loop_id: loop_id, execution_token: execution_token,
               lease_duration: lease_duration, max_duration: max_duration, logger: logger)
      hb.start
      begin
        yield hb
      ensure
        # Deregister BEFORE the caller's canonical completion so the two never race
        # on lease_expires_at. Idempotent.
        hb.stop
      end
    end

    attr_reader :loop_id, :execution_token, :lease_duration, :max_duration

    def initialize(loop_id:, execution_token:, lease_duration:, max_duration: nil, logger: nil)
      @loop_id         = loop_id
      @execution_token = execution_token
      @lease_duration  = lease_duration.to_f
      # The owning agent's legal turn bound, forwarded to the renewer to size the
      # leak ceiling (max_duration + grace). A legitimate turn — capped at
      # max_duration by the agent's own contract — is therefore never dropped.
      @max_duration    = max_duration
      @logger          = logger || (defined?(Rails) ? Rails.logger : nil)
      @renewer         = SolidLoop::LeaseRenewer.instance
      @key             = nil
    end

    # Register this turn with the shared renewer. Idempotent.
    def start
      return self if @key

      @key = @renewer.register(
        loop_id: @loop_id, execution_token: @execution_token,
        lease_duration: @lease_duration, max_duration: @max_duration
      )
      self
    end

    # True once a conditional renew for THIS turn touched 0 rows (the lease is no
    # longer ours). Thread-safe; readable from the main path between chunks.
    def lost?
      return false unless @key

      @renewer.lost?(@key)
    end

    # Raise if the heartbeat has lost the lease. Call this on the main path
    # immediately before any canonical write/checkpoint.
    def check!
      raise SolidLoop::LostLease, "lease for loop #{@loop_id} lost (generation rotated away)" if lost?
    end

    # Idempotent. Deregisters this turn from the shared renewer so no further renew
    # fires for it. The renewer thread and its connection are process-scoped and
    # outlive individual turns by design (that is the whole point of the shared
    # renewer), so `stop` here does NOT tear down the thread — it only unregisters.
    def stop
      key  = @key
      @key = nil
      @renewer.deregister(key) if key
      nil
    end
  end
end
