# This migration comes from solid_loop (originally 20260819000100)
class SolidLoopAddRetentionIndexes < ActiveRecord::Migration[7.1]
  # Retention sweeps select by age. Without these, `SolidLoop.prune!` seq-scans
  # exactly the tables it exists to keep small — the more overdue the cleanup,
  # the more expensive the query that performs it.
  #
  # Built CONCURRENTLY (hence no DDL transaction): these tables are append-only
  # hot paths — every LLM turn and every inbound MCP request writes one — and an
  # ACCESS EXCLUSIVE lock for the duration of a plain index build would stall
  # agents on a table that is, by construction, already large by the time an
  # operator reaches for retention.
  disable_ddl_transaction!

  def change
    add_index :solid_loop_events, :created_at,
              name: "index_solid_loop_events_on_created_at",
              algorithm: :concurrently, if_not_exists: true

    add_index :solid_loop_mcp_inbound_sessions, :created_at,
              name: "index_solid_loop_mcp_inbound_sessions_on_created_at",
              algorithm: :concurrently, if_not_exists: true
  end
end
