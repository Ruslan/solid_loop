module SolidLoop
  class ToolExecutionJob < ApplicationJob
    queue_as :solid_loop_tool

    # `reaper_lease_token` (optional): when the reaper's case 2 re-enqueues a
    # stalled tool call it FIRST CAS-claims the per-tool lease under the loop
    # lock and hands its token here, so two racing reapers resolve to exactly one
    # re-enqueue (the loser's CAS gets 0 rows). A normal dispatch omits it and the
    # job self-claims a fresh lease below.
    def perform(tool_call_id, execution_token = nil, reaper_lease_token = nil)
      # A tool job must carry the generation token it was dispatched with.
      # A job without one (legacy/host-enqueued) is not part of any current
      # generation: fail closed instead of adopting the loop's token.
      return if execution_token.nil?

      # Pre-fetch basic objects to determine the agent class. The token fence
      # here is a plain generation check (no lease acquired yet); a stale job
      # no-ops silently — there is nothing to reconcile.
      tool_call = SolidLoop::ToolCall.find(tool_call_id)
      message = tool_call.message
      loop_model = message.loop
      loop_model.reload
      return unless loop_model.running? && loop_model.execution_token == execution_token

      # Reconciliation wrapper (findings 4/5/9): begin reconciliation immediately
      # after loading the loop/tool IDs and INCLUDE everything that used to sit
      # OUTSIDE the begin — agent resolution (a renamed/missing agent method),
      # sequential-mode evaluation, the lease claim aftermath, builder creation,
      # and `configure_tool_middlewares`. A non-graceful error at ANY of these
      # steps fails the loop VISIBLY under the fence instead of stranding it
      # `running` / reaping-and-retrying it forever. The context is built up
      # front (with lease_token nil until claimed) so a PRE-LEASE error still has
      # a generation-fenced failure path: `reconcile_failure!` transitions the
      # loop to failed under the execution_token even when no tool lease was held.
      # Hard kills (SIGKILL / an Exception outside StandardError) still fall
      # through to the reaper's case 2, which re-invokes with the SAME stable key.
      context = SolidLoop::Pipeline::ToolContext.new(tool_call_id: tool_call_id)
      context.tool_call = tool_call
      context.message = message
      context.loop = loop_model
      context.execution_token = execution_token
      context.lease_token = nil

      begin
        agent = loop_model.agent

        # Token fencing + the executed_at checkpoint keep every mode safe against
        # stale/duplicate jobs. The first-unresolved boundary is the *ordering*
        # invariant: it only applies when the agent opts into sequential
        # execution (parallel mode deliberately runs the turn's jobs in any
        # order). The check runs under the parent assistant message lock — the
        # same lock ResponseCreation resolves calls under — so it cannot race a
        # result landing.
        if agent.sequential_tool_calls?
          first_unresolved_id = nil
          message.with_lock do
            first_unresolved_id = loop_model.unresolved_tool_calls.first&.id
          end

          unless first_unresolved_id == tool_call.id
            # A stray/duplicate/out-of-order job must not stall the turn:
            # no-op, but re-dispatch the actual head so ordering self-heals. Route
            # through enqueue! so a silently-aborted re-dispatch surfaces (job
            # retries) instead of leaving the head-of-line call unrun.
            SolidLoop.enqueue!(self.class, first_unresolved_id, execution_token) if first_unresolved_id
            return
          end
        end

        # The per-tool_call lease (the SECOND fence token).
        # `execution_token` above is the generation fence (shared by every tool of
        # the turn); the `lease_token` here is per-tool, so the reaper can reclaim
        # ONE dead parallel tool without fencing its healthy siblings. The lease is
        # derived to strictly outlive the tool client timeout, so a healthy
        # long-running tool can never lose its lease to a reaper.
        lease_token =
          if tool_call.executed_at?
            # Already checkpointed but re-dispatched: the tool BODY must not run
            # again (executed_at is the terminal exactly-once guard). This path
            # exists so a call whose CONTINUATION (canonical response + successor)
            # was dropped — a crash after executed_at, reclaimed by reaper case 2 —
            # is completed: ToolExecution restores the checkpoint and ResponseCreation
            # commits the continuation (its own idempotent `response_message` check
            # makes a duplicate delivery harmless). No lease is needed or held.
            nil
          elsif reaper_lease_token
            # Reaper path: the lease was already CAS-claimed under the loop lock and
            # handed here. ADOPT it only if we STILL hold it (a worker that took over
            # after the reaper enqueued would have rotated it). No-op otherwise.
            return unless tool_call.lease_held_by?(reaper_lease_token)

            reaper_lease_token
          else
            # Normal dispatch: self-claim UNDER THE LOOP LOCK.
            #
            # SECONDARY race (clean-resume violation): the generation was validated
            # by the `reload` at the top of `perform`, but claiming the ToolCall
            # lease independently leaves a window in which a pause/resume can rotate
            # G1→G2 and revoke old leases BETWEEN the two. A stale worker would then
            # install a FRESH lease on the ToolCall without re-checking the loop,
            # and the legitimate G2 job could not claim until that lease expired (a
            # full tool-TTL delay before reaper case 2 repairs it). Fix: re-validate
            # `running + execution_token` under the loop row lock and claim the lease
            # in the SAME locked scope (loop → tool_call order). A rotation that
            # commits before we take the lock is now seen here → no-op; one that
            # arrives after blocks on the loop lock and rotates cleanly afterward.
            minted = claim_lease_under_loop_lock(loop_model, tool_call, execution_token, agent)
            if minted.nil?
              # Observability: the CAS minted nothing — either the
              # generation rotated away under us (stale worker no-op) or a DIFFERENT
              # live per-tool lease still holds this call (e.g. a host-side
              # paused→running resume that re-enqueued this job WITHOUT revoking the
              # gated tool_call's unexecuted lease — see SolidLoop::Base#resume!,
              # which NULLs lease_token/leased_until before re-enqueue). Without this
              # log the strand is invisible: no error, no event, the loop just waits
              # out the lease TTL / reaper. Reload so the logged lease reflects the
              # holder we lost to, not our stale in-memory copy — guarded so a
              # concurrent teardown of the row can't turn this pure-observability
              # path into a raise (a log must never change control flow).
              begin
                tool_call.reload
              rescue ActiveRecord::RecordNotFound
                nil
              end
              Rails.logger.warn(
                "ToolExecutionJob: tool lease claim lost — another live lease holds " \
                "this tool_call; job no-op (loop may strand until lease TTL/reaper). " \
                "tool_call_id=#{tool_call.id} loop_id=#{loop_model.id} " \
                "lease_token=#{tool_call.lease_token.inspect} " \
                "leased_until=#{tool_call.leased_until.inspect} " \
                "executed_at=#{tool_call.executed_at.inspect}"
              )
              return
            end

            minted
          end

        tool_call.reload
        context.tool_call = tool_call
        context.lease_token = lease_token

        builder = SolidLoop::Pipeline::Builder.new(SolidLoop.tool_middlewares.middlewares)
        agent.configure_tool_middlewares(builder)
        pipeline = SolidLoop::Pipeline.new(builder.middlewares)

        pipeline.call(context)
      rescue StandardError => e
        # If this generation (+ lease, when one was held) still owns the call under
        # the row lock we reconciled it to `failed` (durable) — swallow so ActiveJob
        # does not retry endlessly. If ownership was already rotated away
        # (pause/stop/reclaim), re-raise so a genuinely-unhandled error stays
        # visible. A pre-lease error takes the no-lease, generation-fenced path.
        raise unless reconcile_failure!(loop_model, tool_call, context, e)
      end
    end

    private

    # Claim the per-tool lease UNDER the loop row lock, after re-validating that
    # THIS generation still owns the loop (SECONDARY claim-under-lock race). Lock
    # order loop → tool_call. Returns the minted lease token, or nil when either
    # the generation rotated away (stale worker — no-op) or the CAS claimed 0 rows
    # (a live sibling lease, or the row became executed under us). No lease is
    # installed on a loop we no longer own, so the legitimate next-generation job
    # never waits out a stale lease's TTL.
    def claim_lease_under_loop_lock(loop_model, tool_call, execution_token, agent)
      minted = nil
      loop_model.with_lock do
        next unless loop_model.running? && loop_model.execution_token == execution_token

        candidate = SecureRandom.uuid
        now = Time.current
        claimed = SolidLoop::ToolCall
          .where(id: tool_call.id, executed_at: nil)
          .where("lease_token IS NULL OR leased_until < ?", now)
          .update_all(lease_token: candidate, leased_until: now + SolidLoop.config.tool_lease_duration(agent), updated_at: now)
        minted = candidate if claimed.positive?
      end
      minted
    end

    # Fence-checked reconciliation for the tool job (findings 4/9). Delegates to
    # the ONE shared helper so the job's and the middleware's semantics cannot
    # drift. The helper does the BOTH-token ownership gate ITSELF under the
    # loop→tool_call row locks (NOT via `transition_status`'s block, which cannot
    # abort the loop write) and only terminalizes when both tokens validate — so a
    # stale worker whose per-tool lease was rotated away never fails the loop the
    # current owner is running. Returns true ⇒ handled (swallow); false ⇒ re-raise.
    def reconcile_failure!(loop_model, tool_call, context, error)
      SolidLoop::ToolFailureReconciler.reconcile!(
        loop_model:      loop_model,
        tool_call:       tool_call,
        execution_token: context.execution_token,
        lease_token:     context.lease_token,
        error:           error
      )
    end
  end
end
