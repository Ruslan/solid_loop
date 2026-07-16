module SolidLoop
  module ToolMiddlewares
    class ErrorHandling
      def initialize(app)
        @app = app
      end

      # Errors the tool path terminalizes in-line (loop → failed) and then
      # SWALLOWS (never re-raised), so ActiveJob does not retry a durable,
      # already-recorded failure. Everything else re-raises to the job-level
      # reconciliation wrapper (findings 4/9), which fails the loop under the
      # BOTH-token fence — closing the "stranded running" gap for a renamed
      # agent method or a middleware bug. A CancellationError is fenceless: it
      # fires precisely when this generation already lost the token (pause/stop).
      GRACEFUL_ERRORS = [
        SolidLoop::CancellationError,
        SolidLoop::McpError
      ].freeze

      def call(env)
        begin
          @app.call(env)
          # Re-raise if exception was caught by inner layer but left in env
          raise env.exception if env.exception
        rescue StandardError => e
          raise e unless graceful_error?(e)

          handle_exception(env, e)
          # Swallowed: expose it for outer inspection (tests) but do NOT re-raise
          # — the failure is already durable in the DB.
          env.exception = e
        end
      end

      private

      def graceful_error?(e)
        GRACEFUL_ERRORS.any? { |klass| e.is_a?(klass) }
      end

      def handle_exception(env, e)
        # A cancellation fires when this generation lost the token (pause/stop):
        # the reconciler short-circuits it (the new generation owns both loop and
        # call). Everything else terminalizes through the ONE shared helper so this
        # graceful path and the job-level reconciler share EXACTLY the semantics.
        # Finding 9, failure path: the helper does the BOTH-token gate ITSELF under
        # the loop→tool_call row locks and only fails the loop when both tokens
        # validate, so a stale worker whose per-tool lease was rotated away (its
        # lease expired while alive, reaper case 2 reclaimed the ToolCall) never
        # terminalizes the loop the CURRENT owner is running. `transition_status`'s
        # block CANNOT do this — it performs the loop update after yielding
        # regardless, so a `next` on lease mismatch skipped only the ToolCall write.
        return if e.is_a?(SolidLoop::CancellationError)
        return unless env.loop

        SolidLoop::ToolFailureReconciler.reconcile!(
          loop_model:      env.loop,
          tool_call:       env.tool_call,
          execution_token: env.execution_token,
          lease_token:     env.lease_token,
          error:           e
        )
      end
    end
  end
end
