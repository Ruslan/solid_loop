# This migration comes from solid_loop (originally 20260709000100)
class SolidLoopCreateMcpInboundSessions < ActiveRecord::Migration[7.1]
  def change
    create_table :solid_loop_mcp_inbound_sessions do |t|
      t.string :server_name, null: false, index: true
      t.string :session_id, null: false, index: { unique: true }
      # Human-readable label of the authorizer's principal, for the admin UI.
      t.string :principal
      t.datetime :last_used_at
      # DELETE terminates the session instead of destroying the row: a client
      # must not be able to erase its own audit trail (events hang off this row).
      t.datetime :terminated_at

      t.timestamps
    end
  end
end
