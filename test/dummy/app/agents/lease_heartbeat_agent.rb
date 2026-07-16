# A TestAgent variant for the LLM lease heartbeat specs
# (docs/decisions/durable_attempt_lease.md). It installs a GATE middleware at a
# chosen point in the LLM pipeline that BLOCKS the worker thread (on a real
# latch) for longer than the claim-time lease. While the worker is blocked —
# healthy but silent — the background LeaseHeartbeat must keep renewing the lease
# so the reaper never reclaims a LIVE turn.
#
# state["gate_at"]:
#   "mcp_init"   — block INSIDE MCP init (AgentInitialization), i.e. BEFORE the
#                  first chunk. Models a long prefill / slow MCP handshake whose
#                  duration is NOT bounded by read_timeout.
#   "mid_stream" — block AFTER the network call / shell but BEFORE ResponseParsing
#                  commits. Models a long healthy stream with many small
#                  inter-chunk gaps (total duration > read_timeout + margin).
class LeaseHeartbeatAgent < LeaseTestAgent
  # Process-local latches so a spec can observe "the worker is now blocked" and
  # then release it. Keyed by the loop id.
  BLOCKED   = Concurrent::Hash.new
  RELEASE   = Concurrent::Hash.new

  def self.reset!
    BLOCKED.clear
    RELEASE.clear
  end

  def self.gate_for(loop_id)
    RELEASE[loop_id] ||= Concurrent::CountDownLatch.new(1)
    BLOCKED[loop_id] ||= Concurrent::CountDownLatch.new(1)
  end

  # Expose a tiny read_timeout via state so the derived lease
  # (read_timeout + lease_margin) is small enough that the gate-blocked worker
  # comfortably outlives the ORIGINAL lease within the spec's time budget — the
  # heartbeat (cadence ~lease/4) must renew it before it expires.
  def llm_provider
    provider = super
    if (rt = loop_record.state["read_timeout"])
      provider = provider.merge(read_timeout: Integer(rt))
    end
    provider
  end

  def configure_llm_middlewares(builder)
    super

    case loop_record.state["gate_at"]
    when "mcp_init"
      builder.insert_before(SolidLoop::Middlewares::AgentInitialization, GateMiddleware)
    when "mid_stream"
      builder.insert_before(SolidLoop::Middlewares::ResponseParsing, GateMiddleware)
    end
  end

  class GateMiddleware
    def initialize(app) = @app = app

    def call(env)
      loop_id = env.loop.id
      LeaseHeartbeatAgent.gate_for(loop_id)
      LeaseHeartbeatAgent::BLOCKED[loop_id].count_down
      # Block the worker thread. The heartbeat (a separate thread on its own DB
      # connection) keeps renewing the lease meanwhile.
      LeaseHeartbeatAgent::RELEASE[loop_id].wait(15)
      @app.call(env)
    end
  end
end
