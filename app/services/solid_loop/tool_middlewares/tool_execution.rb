module SolidLoop
  module ToolMiddlewares
    class ToolExecution
      def initialize(app)
        @app = app
      end

      # LOCK ORDER (the tool canonical-write fence): loop row → tool_call → message,
      # deterministic ascending id where several rows of one kind are locked.
      # ToolExecution takes the first two rungs (loop, tool_call); ResponseCreation
      # continues onto the message rung under the SAME loop lock. The both-token
      # validation AND every canonical write are held under the LOOP row lock, so a
      # pause/resume/stop (which only takes the loop lock) cannot slip between
      # validation and the write: with the loop FOR UPDATE-locked,
      # `loop.execution_token` and `tool_call.lease_token` cannot change between
      # validation and mutation, so a stale/revoked worker writes NOTHING.
      #
      # CRITICAL: the tool BODY runs OUTSIDE the loop lock. A long-running tool
      # holding the loop lock would serialize pause/stop/resume behind it — the
      # very thing the fence exists to make safe. The side effect (at-least-once)
      # may run even for a worker that ultimately loses the fence — that discarded
      # effect is the documented at-least-once boundary (the stable ToolCall key
      # dedupes). Only the validate-then-write step is locked.
      def call(env)
        # Terminal (executed_at) OR already has a canonical response (a crash
        # between the response commit and the executed_at checkpoint): the tool
        # BODY must NOT re-run. Take the fenced backfill+restore path only.
        if env.tool_call.executed_at? || env.tool_call.response_message
          resolve_from_checkpoint(env)
          return @app.call(env)
        end

        # Run the tool body WITHOUT any loop lock held (a long tool must never
        # serialize pause/stop/resume behind the loop lock). The side effect is
        # at-least-once; the canonical write below is what the fence guards.
        execute_once(env)

        # Test-only failpoint (no-op in production): runs AFTER the tool body and
        # BEFORE the loop lock is acquired, so a concurrency spec can commit a
        # racing pause/stop in exactly this window and prove the subsequent
        # under-lock validation fences the now-stale worker out.
        env.metadata[:before_lock_acquire]&.call

        env.loop.with_lock do
          env.tool_call.with_lock do
            # Re-check under the fence: a concurrent worker may have written the
            # response/checkpoint while our body ran. If so, restore instead of
            # writing a second canonical result.
            backfill_checkpoint_from_response(env)

            if env.tool_call.executed_at?
              restore_checkpoint(env)
              next
            end

            # The canonical `executed_at` + result write
            # is fenced with BOTH tokens while the LOOP row is still locked, so a
            # worker whose per-tool lease was revoked (pause/reclaim) or whose
            # generation was rotated away writes NOTHING canonical. `executed_at`
            # stays the terminal exactly-once guard.
            unless canonical_write_owned?(env)
              env.metadata[:tool_write_fenced_out] = true
              return
            end

            # Test-only failpoint (no-op in production): a callable placed here
            # runs INSIDE the loop lock, AFTER the both-token validation and
            # BEFORE the canonical write, so a concurrency spec can attempt a
            # racing pause/stop at exactly that interleaving and prove the loop
            # row lock serializes it. Harmless when absent.
            env.metadata[:after_validate_before_write]&.call

            env.tool_call.update!({
              is_success: env.is_success,
              result: env.result,
              duration: env.duration || 0.0,
              executed_at: Time.current,
              lease_token: nil,
              leased_until: nil
            }.merge(env.metadata.key?(:mcp_session_id) ? { mcp_session_id: env.metadata[:mcp_session_id] } : {}))
            env.loop.increment!(:duration_tools, env.duration) if env.duration.to_f.nonzero?
          end
        end

        @app.call(env)
      end

      private

      # Terminal / already-responded path: no tool body ran. Backfill the
      # executed_at checkpoint (fenced) if a response exists without one, then
      # restore env.result/duration/is_success from the checkpoint. Under the same
      # loop→tool_call lock order as the write path.
      def resolve_from_checkpoint(env)
        env.loop.with_lock do
          env.tool_call.with_lock do
            backfill_checkpoint_from_response(env)
            restore_checkpoint(env)
          end
        end
      end

      # BOTH-token ownership check for the canonical tool write.
      # Both the loop row and the tool_call row are FOR UPDATE-locked
      # by the enclosing `with_lock`s, so `loop.execution_token` and the tool
      # lease columns are fresh AND frozen for the duration of the write. Ownership
      # requires: the loop is still `running` on THIS generation AND this worker
      # still holds a live per-tool lease. No `reload` needed — the row is locked,
      # not merely re-read (a reload is not a fence).
      def canonical_write_owned?(env)
        return false if env.execution_token.blank? || env.lease_token.blank?

        loop_record = env.loop
        return false unless loop_record.running? && loop_record.execution_token == env.execution_token

        env.tool_call.lease_held_by?(env.lease_token)
      end

      # Cleanup 3 — the executed_at backfill is a canonical ToolCall mutation, so
      # it runs under the SAME loop+tool_call locks and only when this generation
      # still owns the loop. A stale worker must not backfill a checkpoint either.
      # (It is a genuine no-op recovery — re-deriving the checkpoint from an
      # already-committed response — but keeping it fenced means a revoked worker
      # writes NOTHING to the ToolCall.)
      def backfill_checkpoint_from_response(env)
        return if env.tool_call.executed_at?
        # Generation fence only — NO per-tool lease check here (both-token exempt):
        # this backfill derives the checkpoint from an ALREADY-CANONICAL response
        # message and invokes NO tool, so there is no at-least-once side effect to
        # fence and nothing a stale lease could double-write. Requiring the loop to
        # still own THIS generation is sufficient to keep a revoked worker from
        # writing to the ToolCall; a live-lease requirement would only wrongly block
        # the legitimate recovery of a response committed under an earlier lease.
        return unless env.execution_token.present? &&
                      env.loop.running? && env.loop.execution_token == env.execution_token

        response = env.tool_call.response_message
        return unless response

        env.tool_call.update!(
          executed_at: response.created_at,
          result: env.tool_call.result.presence || response.content,
          is_success: env.tool_call.is_success.nil? ? true : env.tool_call.is_success
        )
      end

      def execute_once(env)
        return if env.skip_execution?

        mcp_tool = env.loop.mcp_tools.find_by(name: env.tool_call.function_name)
        if mcp_tool
          execute_mcp_tool(env, mcp_tool)
        else
          env.result = build_unknown_tool_message(env)
          env.is_success = false
          env.duration = 0.0
        end
      end

      def restore_checkpoint(env)
        env.result = env.tool_call.result
        env.duration = env.tool_call.duration
        env.is_success = env.tool_call.is_success
      end

      def execute_mcp_tool(env, mcp_tool)
        result_hash = mcp_tool.call(
          agent: env.agent,
          arguments: env.tool_call.arguments,
          tool_call: env.tool_call
        )

        env.result = result_hash[:result]
        env.duration = result_hash[:duration]
        env.is_success = result_hash[:success]

        # Cleanup 3 — mcp_session_id is telemetry (which session served the call),
        # not a canonical checkpoint. Do NOT write it here (unfenced): a stale
        # worker whose lease was revoked would otherwise overwrite it. Stash it
        # and let the FENCED canonical update below persist it, so only the owning
        # worker records it.
        env.metadata[:mcp_session_id] = mcp_tool.mcp_session_id

        env.metadata[:mcp_request_data] = result_hash[:request_data]
        env.metadata[:mcp_response_data] = result_hash[:response_data]
        env.metadata[:mcp_log] = result_hash[:log]
        env.metadata[:mcp_url] = "mcp://#{mcp_tool.mcp_session.mcp_name}/#{mcp_tool.name}"
      end

      def build_unknown_tool_message(env)
        available_tools = env.loop.mcp_tools.pluck(:name).uniq.sort
        tools_list = available_tools.any? ? available_tools.map { |name| "- #{name}" }.join("\n") : "- none"

        <<~MSG.strip
          Tool call rejected: `#{env.tool_call.function_name}`

          I could not find a tool with that name in this loop.
          Please pick one of the available tools below and try again.

          Available tools:
          #{tools_list}
        MSG
      end
    end
  end
end
