module SolidLoop
  class Loop < ApplicationRecord
    belongs_to :subject, polymorphic: true, optional: true
    has_many :messages, class_name: "SolidLoop::Message", foreign_key: :loop_id, dependent: :destroy
    has_many :tool_calls, through: :messages, class_name: "SolidLoop::ToolCall"
    has_many :events, class_name: "SolidLoop::Event", foreign_key: :loop_id, dependent: :destroy
    has_many :mcp_sessions, class_name: "SolidLoop::McpSession", foreign_key: :loop_id, dependent: :destroy
    has_many :mcp_tools, through: :mcp_sessions

    def agent
      return nil unless agent_class_name.present?
      agent_class_name.constantize.new(self)
    end

    enum :status, {
      init: "init",
      queued: "queued",
      running: "running",
      paused: "paused",
      completed: "completed",
      failed: "failed"
    }, default: :init



    after_update_commit :broadcast_status_change, if: :saved_change_to_status?

    private

    def broadcast_status_change
      ActiveSupport::Notifications.instrument("solid_loop.loop_status_changed", loop: self)
    end
  end
end
