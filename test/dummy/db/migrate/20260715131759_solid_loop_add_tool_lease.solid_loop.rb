# This migration comes from solid_loop (originally 20260715000300)
class SolidLoopAddToolLease < ActiveRecord::Migration[7.1]
  # The per-tool_call lease for the durable lease + reaper design
  # (docs/decisions/durable_attempt_lease.md): a SECOND
  # fence token that lets the reaper reclaim ONE dead parallel tool without
  # fencing its healthy siblings (parallel tools are the shipped default:
  # Base#sequential_tool_calls? => false).
  #
  # Additive, per the ADR: both columns are nullable. `executed_at` stays the
  # terminal exactly-once-in-DB checkpoint; the lease is only load-bearing while
  # a tool call is unresolved (executed_at IS NULL).
  def up
    # lease_token  — the per-tool second fence token (a fresh uuid per claim).
    # leased_until — when the lease expires; a healthy tool's client raises before
    #                this (duration derived to strictly outlive the tool timeout),
    #                so a live worker never holds an expired lease.
    add_column :solid_loop_tool_calls, :lease_token, :string
    add_column :solid_loop_tool_calls, :leased_until, :datetime

    # The reaper (case 2) scans unresolved tool calls whose lease is expired or
    # absent. The partial index keeps the scan cheap and excludes terminal
    # (executed_at set) rows — they are never reclaimed.
    add_index :solid_loop_tool_calls, :leased_until,
      where: "executed_at IS NULL",
      name: "index_solid_loop_tool_calls_on_leased_until_unresolved"
  end

  def down
    remove_index :solid_loop_tool_calls,
      name: "index_solid_loop_tool_calls_on_leased_until_unresolved"
    remove_column :solid_loop_tool_calls, :leased_until
    remove_column :solid_loop_tool_calls, :lease_token
  end
end
