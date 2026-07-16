module SolidLoop
  class McpSession < ApplicationRecord
    self.table_name = "solid_loop_mcp_sessions"

    belongs_to :loop, class_name: "SolidLoop::Loop", inverse_of: :mcp_sessions
    has_many :mcp_tools, class_name: "SolidLoop::McpTool", foreign_key: :mcp_session_id, dependent: :destroy, inverse_of: :mcp_session
    has_many :tool_calls, class_name: "SolidLoop::ToolCall", foreign_key: :mcp_session_id, dependent: :nullify, inverse_of: :mcp_session

    validates :mcp_name, presence: true, uniqueness: { scope: :loop_id }
    validates :session_id, presence: true
  end
end
