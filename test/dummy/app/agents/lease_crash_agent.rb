# A TestAgent variant used by the durable-lease + reaper specs to simulate a
# HARD kill at a chosen point in the LLM turn. It injects a failpoint middleware
# that raises SimulatedHardCrash — a subclass of Exception, NOT StandardError —
# so neither the ErrorHandling middleware nor the LlmCompletionJob reconciliation
# wrapper (both rescue StandardError) catch it. No DB reconciliation happens, so
# the loop is left mid-flight exactly as a real process kill would leave it. The
# spec then rewinds lease_expires_at into the past and runs the REAL reaper.
#
# state["crash_at"]:
#   "after_claim" — crash before NetworkCalling (loop is running + leased, no
#                   assistant shell, no HTTP call made)
#   "mid_stream"  — crash inside ResponseParsing, AFTER the network call landed
#                   (an assistant shell exists, partial streamed) but BEFORE the
#                   canonical commit. This is the at-least-once boundary.
class LeaseCrashAgent < LeaseTestAgent
  class SimulatedHardCrash < Exception; end

  def configure_llm_middlewares(builder)
    super

    case loop_record.state["crash_at"]
    when "after_claim"
      builder.insert_before(
        SolidLoop::Middlewares::NetworkCalling,
        CrashBeforeNetwork
      )
    when "mid_stream"
      # Pipeline nesting: NetworkCalling is OUTER of ResponseParsing (it runs the
      # HTTP call, then calls the inner app which is ResponseParsing, which
      # commits). Inserting this crash BETWEEN them (before ResponseParsing) means
      # NetworkCalling has already done the HTTP call + streamed the shell; this
      # middleware then raises on the way DOWN, before ResponseParsing commits.
      builder.insert_before(
        SolidLoop::Middlewares::ResponseParsing,
        CrashAfterNetwork
      )
    end
  end

  # Crash on the way DOWN, before the network call.
  class CrashBeforeNetwork
    def initialize(app) = @app = app

    def call(_env)
      raise SimulatedHardCrash, "simulated hard kill after claim"
    end
  end

  # NetworkCalling (outer) already ran the HTTP call and streamed the shell;
  # crash here on the way DOWN, before ResponseParsing (inner) commits the turn.
  class CrashAfterNetwork
    def initialize(app) = @app = app

    def call(_env)
      raise SimulatedHardCrash, "simulated hard kill mid-stream (post-network, pre-commit)"
    end
  end
end
