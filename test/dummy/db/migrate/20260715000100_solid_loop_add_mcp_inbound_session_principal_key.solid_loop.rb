# This migration comes from solid_loop (originally 20260715000100)
class SolidLoopAddMcpInboundSessionPrincipalKey < ActiveRecord::Migration[7.1]
  def change
    # Stable identity of the authenticated principal (NOT the display label in
    # `principal`): every in-session POST/DELETE is scoped to it so principal B
    # cannot ride principal A's session_id. Nullable + backfilled to the label
    # for rows minted before this column existed (see Mcp::Server).
    add_column :solid_loop_mcp_inbound_sessions, :principal_key, :string

    # Stable per-mount/endpoint identity. `server_name` comes from the toolset
    # CLASS, so two mounts of the same class shared one namespace; the mount key
    # (defaults to server_name) separates them. Session lookup scopes to it.
    add_column :solid_loop_mcp_inbound_sessions, :mount_key, :string

    # Records the acting principal on each inbound event, so an audit row shows
    # who actually invoked (not just who initialized the session).
    add_column :solid_loop_events, :principal_key, :string

    reversible do |dir|
      dir.up do
        execute <<~SQL.squish
          UPDATE solid_loop_mcp_inbound_sessions
          SET principal_key = principal
          WHERE principal_key IS NULL
        SQL
        execute <<~SQL.squish
          UPDATE solid_loop_mcp_inbound_sessions
          SET mount_key = server_name
          WHERE mount_key IS NULL
        SQL
      end
    end

    add_index :solid_loop_mcp_inbound_sessions,
              [ :mount_key, :session_id ],
              name: "index_solid_loop_mcp_inbound_sessions_on_mount_and_session"
  end
end
