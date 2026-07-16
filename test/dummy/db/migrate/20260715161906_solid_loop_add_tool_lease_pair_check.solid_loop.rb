# This migration comes from solid_loop (originally 20260715000500)
class SolidLoopAddToolLeasePairCheck < ActiveRecord::Migration[7.1]
  # The tool-lease-pair CHECK (docs/decisions/durable_attempt_lease.md).
  #
  # `solid_loop_tool_calls.lease_token` and `.leased_until` are the two halves of
  # ONE per-tool lease, but they were independently nullable. A malformed
  # unresolved row with `lease_token` SET but `leased_until` NULL is never
  # reclaimable: the reaper's `lease_token IS NULL OR leased_until < now` predicate
  # is false (token present) OR NULL (NULL comparison) — never true — so the row
  # can never be re-claimed, and `lease_held_by?` (requires `leased_until.present?`)
  # rejects it too. The pair must be atomically both-set or both-NULL.
  #
  # Additive per the ADR (single-consumer dev DB — no online rollout): HEAL any
  # mismatched UNRESOLVED row (clear BOTH halves so the reaper can reclaim it) then
  # add the invariant VALID. Resolved rows (executed_at set) are left untouched —
  # the lease is not load-bearing once a call is terminal, and a legacy resolved
  # row carrying a half-lease is harmless — but the CHECK below still covers them,
  # so heal any mismatched row regardless to keep the constraint addable.
  def up
    execute(<<~SQL)
      UPDATE solid_loop_tool_calls
      SET lease_token = NULL, leased_until = NULL
      WHERE (lease_token IS NULL) <> (leased_until IS NULL)
    SQL

    execute(<<~SQL)
      ALTER TABLE solid_loop_tool_calls
      ADD CONSTRAINT tool_lease_pair_both_or_neither
      CHECK ((lease_token IS NULL) = (leased_until IS NULL))
    SQL
  end

  def down
    execute("ALTER TABLE solid_loop_tool_calls DROP CONSTRAINT IF EXISTS tool_lease_pair_both_or_neither")
  end
end
