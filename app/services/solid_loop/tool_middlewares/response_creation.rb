module SolidLoop
  module ToolMiddlewares
    class ResponseCreation
      def initialize(app)
        @app = app
      end

      def call(env)
        created_message = nil

        # LOCK ORDER (the tool canonical-write fence): loop row → tool_call → message,
        # continuing the order ToolExecution began. The LOOP row lock is held
        # across BOTH the both-token validation AND the canonical response +
        # continuation, so a pause/resume/stop (which only takes the loop lock)
        # cannot slip between validation and the write: with the loop FOR
        # UPDATE-locked, `loop.execution_token` and `tool_call.lease_token` are
        # frozen for the whole write. A stale/revoked worker writes NOTHING —
        # no tool response message, no completion transition, no successor job.
        #
        # Response persistence, state advancement and successor-job dispatch
        # commit atomically inside this transaction (SolidLoop requires a
        # same-database transactional job backend): a crash or rollback leaves
        # neither the state change nor a dangling job.
        env.loop.with_lock do
          env.tool_call.with_lock do
          env.message.with_lock do
          # Finding 9 — the canonical tool RESPONSE message + continuation is the
          # second half of the tool completion write; fence it with BOTH tokens
          # too. A worker whose generation was rotated or whose per-tool lease was
          # revoked between ToolExecution and here must write no canonical
          # response and dispatch no successor. The `executed_at` checkpoint
          # (written under the tool_call lock in ToolExecution, itself fenced)
          # remains the terminal exactly-once guard; this guards the message +
          # continuation half against the same stale-worker race.
          return unless canonical_continuation_owned?(env)

          unless env.tool_call.response_message
            created_message = env.loop.messages.create!(
              role: "tool",
              content: env.result,
              tool_call_id: env.tool_call.tool_call_id,
              status: "success"
            )
          end

          # Explicit ordered scope — never rely on association default order.
          tool_calls = env.message.tool_calls.ordered.to_a
          response_ids = env.loop.messages
            .where(role: :tool, tool_call_id: tool_calls.map(&:tool_call_id))
            .where("id > ?", env.message.id)
            .distinct
            .pluck(:tool_call_id)

          next_tool_call = tool_calls.find { |tool_call| !response_ids.include?(tool_call.tool_call_id) }
          all_resolved = next_tool_call.nil?

          # Sequential agents chain the next unresolved call here; parallel
          # agents already enqueued every call up front, so each job only
          # advances the loop once *all* results have landed. The completion
          # gate is identical in both modes and fenced by the execution token,
          # so whichever job commits the final result queues the next LLM turn.
          sequential = (env.agent || env.loop.agent)&.sequential_tool_calls?

          if sequential && next_tool_call
            SolidLoop.enqueue!(SolidLoop::ToolExecutionJob, next_tool_call.id, env.execution_token)
          elsif all_resolved && env.loop.transition_status(
            from: :running,
            to: :queued,
            expected_execution_token: env.execution_token,
            execution_token: nil,
            lease_expires_at: nil
          )
            SolidLoop.enqueue!(SolidLoop::LlmCompletionJob, env.loop.id)
          end
          end # env.message.with_lock
          end # env.tool_call.with_lock
        end # env.loop.with_lock

        if created_message && env.loop.observe_enabled?
          SolidLoop::ObserveBroadcastJob.perform_later(created_message.id)
        end

        @app.call(env)
      end

      private

      # BOTH-token ownership check for the canonical response + continuation.
      # The loop row and tool_call row are already FOR
      # UPDATE-locked by the enclosing `with_lock`s, so their columns are fresh
      # AND frozen for the whole write — no `reload` (a reload is not a fence).
      # Ownership requires the loop still `running` on THIS generation. The tool
      # lease is validated as terminal-OR-mine: by the time control reaches here
      # ToolExecution has cleared the lease on the exactly-once path (executed_at
      # set, lease NULL) — that is a legitimately owned completion. A NON-terminal
      # call whose lease is neither NULL nor ours means a competing worker holds
      # it: bail.
      def canonical_continuation_owned?(env)
        return false if env.execution_token.blank?

        loop_record = env.loop
        return false unless loop_record.running? && loop_record.execution_token == env.execution_token

        return true if env.tool_call.executed_at? && env.tool_call.lease_token.nil?

        env.tool_call.lease_held_by?(env.lease_token)
      end
    end
  end
end
