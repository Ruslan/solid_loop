# A TestAgent variant for the durable-tool-lease specs. It wires the
# in-process LeaseToolTools toolset (no network) and can inject a failpoint into
# the TOOL pipeline that raises SimulatedHardCrash — a subclass of Exception, NOT
# StandardError — so neither the tool ErrorHandling middleware nor the job-level
# reconciliation wrapper (both rescue StandardError) catch it. The tool call is
# then left mid-flight exactly as a real process kill would leave it, and the
# spec runs the REAL SolidLoop.reap! (case 2).
#
# state["tool_crash_at"]:
#   "pre_invocation"    — crash BEFORE ToolExecution runs the tool (lease claimed,
#                         no side effect, no executed_at).
#   "after_executed_at" — crash AFTER ToolExecution wrote executed_at + result but
#                         BEFORE ResponseCreation commits the canonical response +
#                         continuation.
# (An "after the side effect but before executed_at" crash is driven separately
#  by installing a GATE on LeaseToolTools that raises SimulatedHardCrash from
#  inside the tool body — see the spec.)
class LeaseToolAgent < LeaseTestAgent
  class SimulatedHardCrash < Exception; end

  def mcps
    entries = [ { name: :lease_tools, toolset: LeaseToolTools } ]
    # Optionally advertise an HTTP MCP with an operator-set client timeout so the
    # per-call tool-lease derivation must fold it in (the HIGH invariant). The URL
    # is never actually contacted in the lease-derivation spec.
    if (t = loop_record.state["http_tool_timeout"])
      entries << { name: :remote, url: "http://mcp.local", timeout: Integer(t), tools: %w[noop] }
    end
    entries
  end

  def refresh_mcp_tools?
    loop_record.mcp_tools.empty?
  end

  def sequential_tool_calls?
    loop_record.state.fetch("sequential_tool_calls", false)
  end

  # Process-local failpoint callables a tool-write-fence spec installs. Keyed by the
  # tool_call's stable idempotency key, then by hook name
  # (:before_lock_acquire / :after_validate_before_write). ToolExecution invokes
  # them at those exact points so the spec can interleave a racing pause/stop.
  FAILPOINT = Concurrent::Hash.new

  def self.reset_failpoints!
    FAILPOINT.clear
  end

  def configure_tool_middlewares(builder)
    # Cleanup 5 — configure_tool_middlewares now sits INSIDE the tool job's
    # reconciliation wrapper. A raise here (a host bug) must fail the loop VISIBLY
    # under the generation fence, not strand/retry it forever.
    raise loop_record.state["raise_in_config"] if loop_record.state["raise_in_config"]

    if loop_record.state["install_write_failpoint"]
      builder.insert_before(SolidLoop::ToolMiddlewares::ToolExecution, WriteFailpointInstaller)
    end

    case loop_record.state["tool_crash_at"]
    when "pre_invocation"
      builder.insert_before(SolidLoop::ToolMiddlewares::ToolExecution, CrashBeforeInvocation)
    when "after_executed_at"
      # ToolExecution (outer) writes executed_at, then calls the inner app, which
      # is this crash on the way DOWN — before ResponseCreation commits.
      builder.insert_before(SolidLoop::ToolMiddlewares::ResponseCreation, CrashAfterExecutedAt)
    end
  end

  # Copies the spec-registered failpoints for this tool call onto env.metadata
  # BEFORE ToolExecution runs, so ToolExecution can invoke them at its two hook
  # points (:before_lock_acquire, :after_validate_before_write).
  class WriteFailpointInstaller
    def initialize(app) = @app = app

    def call(env)
      hooks = LeaseToolAgent::FAILPOINT[env.tool_call.idempotency_key]
      if hooks
        env.metadata[:before_lock_acquire]          = hooks[:before_lock_acquire]
        env.metadata[:after_validate_before_write]  = hooks[:after_validate_before_write]
      end
      @app.call(env)
    end
  end

  class CrashBeforeInvocation
    def initialize(app) = @app = app

    def call(_env)
      raise SimulatedHardCrash, "simulated hard kill before tool invocation"
    end
  end

  class CrashAfterExecutedAt
    def initialize(app) = @app = app

    def call(_env)
      raise SimulatedHardCrash, "simulated hard kill after executed_at, before continuation"
    end
  end
end
