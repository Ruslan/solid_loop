module SolidLoop
  # A session issued by Mcp::Server to an external MCP client — the inbound
  # mirror of McpSession (which is shaped around the loop and does not apply
  # here). One row per client connection; inbound Events hang off it.
  # See docs/decisions/mcp-server.md.
  class McpInboundSession < ApplicationRecord
    self.table_name = "solid_loop_mcp_inbound_sessions"

    has_many :events, class_name: "SolidLoop::Event", as: :eventable, dependent: :destroy

    validates :server_name, presence: true
    validates :session_id, presence: true, uniqueness: true

    scope :active, -> { where(terminated_at: nil) }

    # Sessions are bound to the authenticated principal's stable key AND the
    # mount identity; in-session lookup scopes to both so a different valid
    # principal cannot ride another caller's session_id. `principal` stays the
    # human-readable label; `principal_key` is the identity. See Mcp::Server.

    def terminated?
      terminated_at.present?
    end
  end
end
