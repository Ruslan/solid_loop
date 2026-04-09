module SolidLoop
  class ToolCall < ApplicationRecord
    belongs_to :message
    belongs_to :mcp_session, class_name: "SolidLoop::McpSession", optional: true

    scope :ordered, -> { order(:id) }

    after_commit { message.broadcast_update }
  end
end
