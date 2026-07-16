module SolidLoop
  class McpTool < ApplicationRecord
    self.table_name = "solid_loop_mcp_tools"

    belongs_to :mcp_session, class_name: "SolidLoop::McpSession", inverse_of: :mcp_tools

    scope :ordered, -> { order(:mcp_session_id, :id) }

    validates :name, presence: true, uniqueness: { scope: :mcp_session_id }

    def to_tool_spec
      {
        type: "function",
        function: {
          name: name,
          description: description,
          parameters: input_schema
        }
      }
    end

    def call(agent:, arguments:, tool_call: nil)
      SolidLoop::McpToolExecutionService.new(self, agent, tool_call: tool_call).call(arguments)
    end
  end
end
