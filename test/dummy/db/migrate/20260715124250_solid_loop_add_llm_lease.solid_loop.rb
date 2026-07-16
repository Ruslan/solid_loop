# This migration comes from solid_loop (originally 20260715000200)
class SolidLoopAddLlmLease < ActiveRecord::Migration[7.1]
  # The LLM lease for the durable lease + reaper design
  # (docs/decisions/durable_attempt_lease.md). LLM path only; the per-tool_call
  # lease columns (leased_until / lease_token) are deliberately NOT added here —
  # a separate migration adds them.
  def up
    # Non-NULL iff an LLM HTTP turn is in flight. The reaper reads
    # (status, lease_expires_at) to find dead turns; NULL means "not in an LLM
    # turn" (tool phase, or terminal). Nullable so pre-existing terminal loops
    # correctly sit at NULL.
    add_column :solid_loop_loops, :lease_expires_at, :datetime

    add_index :solid_loop_loops, [ :status, :lease_expires_at ],
      name: "index_solid_loop_loops_on_status_and_lease"

    # A `running` loop that carries no execution_token cannot be fenced or
    # reclaimed correctly (the token IS the LLM lease/generation fence). Heal any
    # legacy such rows before adding the invariant so the constraint can be added
    # VALID (single-consumer dev DB — no online rollout; see the ADR).
    execute(<<~SQL)
      UPDATE solid_loop_loops
      SET status = 'failed',
          error_message = COALESCE(error_message, 'reconciled: running without execution_token at lease migration'),
          lease_expires_at = NULL
      WHERE status = 'running' AND execution_token IS NULL
    SQL

    execute(<<~SQL)
      ALTER TABLE solid_loop_loops
      ADD CONSTRAINT running_requires_token
      CHECK (status <> 'running' OR execution_token IS NOT NULL)
    SQL
  end

  def down
    execute("ALTER TABLE solid_loop_loops DROP CONSTRAINT IF EXISTS running_requires_token")
    remove_index :solid_loop_loops, name: "index_solid_loop_loops_on_status_and_lease"
    remove_column :solid_loop_loops, :lease_expires_at
  end
end
