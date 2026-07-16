# frozen_string_literal: true

module SolidLoop
  # Durable-lease + reaper tunables. See docs/decisions/durable_attempt_lease.md.
  #
  # The load-bearing invariant is: an LLM turn's lease MUST outlive the HTTP
  # client's read timeout, so a healthy in-flight turn can never be reclaimed by
  # the reaper (its provider client raises first). The lease duration is derived
  # PER CLAIM from the agent's actual `read_timeout` plus `lease_margin`, so the
  # invariant holds by construction rather than by a fragile global-TTL constant.
  class Configuration
    # Seconds added on top of the agent's HTTP read_timeout when deriving a
    # per-claim LLM lease. Must be > 0 so the lease strictly outlives the client
    # timeout. Also acts as the floor when an agent exposes no read_timeout.
    attr_reader :lease_margin

    # A loop sitting in `queued` for longer than this (seconds) is treated by the
    # reaper (case 4) as having lost its enqueued job, and is re-enqueued. Must
    # comfortably exceed normal queue latency so a merely-backlogged loop is not
    # redundantly re-enqueued (the claim CAS dedupes duplicates harmlessly, so a
    # low value is safe-but-wasteful, not incorrect).
    attr_reader :queued_reap_threshold

    # Fallback read_timeout (seconds) used to derive a lease when the agent's
    # `llm_provider` hash carries no `:read_timeout`. Kept in sync with the
    # adapter default (LlmCompletionJob::READ_TIMEOUT).
    attr_reader :default_read_timeout

    # Fallback tool client timeout (seconds) used to derive a per-tool_call lease.
    # Tools do not expose a single uniform read_timeout the way the LLM provider
    # does (a loop can mix in-process toolsets and remote MCP servers, each with
    # its own Faraday timeout — default 60s in Mcp::Client), so the tool lease is
    # derived from THIS configurable ceiling on the slowest tool a healthy worker
    # could still be blocked in. The lease (this + `lease_margin`) must strictly
    # outlive that ceiling so a live, long-running tool is never reclaimed.
    attr_reader :default_tool_timeout

    # Grace period (seconds) added on top of the OWNING AGENT'S `max_duration` to
    # form the lease renewer's per-registration leak ceiling. Once a registration has
    # been renewed for longer than `max_duration + lease_leak_grace` — only possible
    # if a turn NEVER deregistered (a job that skipped its `ensure`, an unreachable
    # death path) — the renewer DROPS it and stops renewing, so its lease lapses and
    # the reaper's case-1 reclaim reclaims the loop; renewer liveness no longer
    # depends on `ensure` ever running.
    #
    # This replaces the old `lease_renew_ceiling_multiplier` (a MULTIPLE of the lease
    # duration), which was WRONG: a healthy turn stays registered for its WHOLE life,
    # so any legitimate stream longer than K lease-widths (e.g. a small `read_timeout`
    # with steady chunks) was dropped and reaper-reclaimed mid-flight, and no long
    # turn could ever complete. Tying the ceiling to the agent's OWN legal turn bound
    # (`max_duration`, its own contract) means a legitimate turn always finishes
    # before the ceiling and is never dropped, while a genuine leak still self-expires
    # shortly after `max_duration`. Must be > 0.
    attr_reader :lease_leak_grace

    # Fallback `max_duration` (seconds) used to size the leak ceiling when a
    # registration is created without one (an out-of-band caller of
    # `LeaseRenewer#register`). Mirrors `SolidLoop::Base#max_duration`'s default (2h).
    attr_reader :default_max_duration

    def initialize
      @lease_margin          = 60
      @queued_reap_threshold = 300
      @default_read_timeout  = SolidLoop::LlmCompletionJob::READ_TIMEOUT
      @default_tool_timeout  = 600
      # 5 minutes past the agent's own legal turn bound: comfortably absorbs clock
      # skew / a straggling final chunk, yet a genuine leak self-expires soon after
      # `max_duration` rather than never.
      @lease_leak_grace      = 300
      @default_max_duration  = 2.hours.to_i
    end

    def lease_margin=(seconds)
      seconds = Integer(seconds)
      raise ArgumentError, "lease_margin must be > 0 (the lease must outlive the client timeout)" unless seconds.positive?

      @lease_margin = seconds
    end

    def queued_reap_threshold=(seconds)
      seconds = Integer(seconds)
      raise ArgumentError, "queued_reap_threshold must be > 0" unless seconds.positive?

      @queued_reap_threshold = seconds
    end

    def default_read_timeout=(seconds)
      seconds = Integer(seconds)
      raise ArgumentError, "default_read_timeout must be > 0" unless seconds.positive?

      @default_read_timeout = seconds
    end

    def default_tool_timeout=(seconds)
      seconds = Integer(seconds)
      raise ArgumentError, "default_tool_timeout must be > 0" unless seconds.positive?

      @default_tool_timeout = seconds
    end

    def lease_leak_grace=(seconds)
      seconds = Integer(seconds)
      raise ArgumentError, "lease_leak_grace must be > 0" unless seconds.positive?

      @lease_leak_grace = seconds
    end

    def default_max_duration=(seconds)
      seconds = Integer(seconds)
      raise ArgumentError, "default_max_duration must be > 0" unless seconds.positive?

      @default_max_duration = seconds
    end

    # Derive an LLM lease duration (seconds) from an agent's configured HTTP read
    # timeout plus the safety margin. The margin GUARANTEES lease > read_timeout,
    # so a live worker never holds an expired lease. A missing/invalid read
    # timeout falls back to `default_read_timeout`.
    def llm_lease_duration(agent)
      read_timeout =
        begin
          Integer(agent.llm_provider[:read_timeout])
        rescue StandardError, TypeError
          nil
        end
      read_timeout = default_read_timeout unless read_timeout&.positive?
      read_timeout + lease_margin
    end

    # Derive a per-tool_call lease duration (seconds) for `agent`. Mirrors the LLM
    # lease so the invariant holds BY CONSTRUCTION: the lease strictly outlives the
    # SLOWEST client an in-flight tool could be blocked in, so a healthy
    # long-running tool can never be reclaimed by the reaper (case 2).
    #
    #   max(default_tool_timeout, slowest resolved HTTP MCP client timeout) + margin
    #
    # HTTP MCP tools use `mcp_config[:timeout] || 60` (Mcp::ClientFactory) — an
    # operator can set this well above `default_tool_timeout`, so it must be folded
    # in. In-process/custom tools expose NO client timeout to derive from, so
    # `default_tool_timeout` is their ceiling. `lease_margin` (validated > 0)
    # guarantees lease > the resolved timeout.
    #
    # Residual (documented): an in-process/custom tool that legitimately runs
    # longer than `default_tool_timeout` MAY be reclaimed → a duplicate invocation.
    # That is harmless — the DB fence yields exactly one canonical result and tools
    # carry the stable `solid_loop:tool_call:#{id}` idempotency key — but operators
    # who run a slow in-process tool must raise `default_tool_timeout` above it.
    def tool_lease_duration(agent = nil)
      max_http = max_http_tool_timeout(agent)
      [ default_tool_timeout, max_http ].compact.max + lease_margin
    end

    private

    # The slowest resolved HTTP MCP client timeout across the agent's `mcps`, or
    # nil if the agent exposes none / cannot be inspected. Matches the resolution
    # in Mcp::ClientFactory#transport_for (`mcp_config[:timeout] || 60` for a url:
    # entry). Defensive: a raising/oddly-shaped `mcps` yields nil (fall back to
    # `default_tool_timeout`) rather than breaking the claim.
    def max_http_tool_timeout(agent)
      return nil unless agent.respond_to?(:mcps)

      timeouts = Array(agent.mcps).filter_map do |mcp_config|
        next unless mcp_config.is_a?(Hash)
        next unless mcp_config[:url] # only HTTP-sugar entries carry a client timeout
        next if mcp_config[:toolset] || mcp_config[:transport]

        Integer(mcp_config[:timeout] || 60)
      end
      timeouts.max
    rescue StandardError
      nil
    end
  end
end
