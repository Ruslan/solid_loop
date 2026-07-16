# This migration comes from solid_loop (originally 20260715000400)
class SolidLoopAddLeaseRunningCheck < ActiveRecord::Migration[7.1]
  # The lease-running CHECK (docs/decisions/durable_attempt_lease.md).
  #
  # `lease_expires_at` is non-NULL ONLY while an LLM HTTP turn is in flight — i.e.
  # only while the loop is `running`. Every non-`running` transition (pause, stop,
  # freeze, fail, complete, requeue, tool phase) is supposed to clear it. This
  # additive CHECK makes that invariant enforced by construction, so a missed
  # clear-site becomes a hard failure instead of a silently stuck lease the reaper
  # re-selects forever.
  #
  # Additive per the ADR: heal any offending rows first (single-consumer dev DB —
  # no online rollout), then add the constraint VALID.
  def up
    # Heal: any non-`running` loop still carrying a lease is stale — NULL it. (A
    # terminal/paused loop is never in an LLM turn, so the lease is meaningless.)
    execute(<<~SQL)
      UPDATE solid_loop_loops
      SET lease_expires_at = NULL
      WHERE lease_expires_at IS NOT NULL AND status <> 'running'
    SQL

    execute(<<~SQL)
      ALTER TABLE solid_loop_loops
      ADD CONSTRAINT lease_requires_running
      CHECK (lease_expires_at IS NULL OR status = 'running')
    SQL
  end

  def down
    execute("ALTER TABLE solid_loop_loops DROP CONSTRAINT IF EXISTS lease_requires_running")
  end
end
