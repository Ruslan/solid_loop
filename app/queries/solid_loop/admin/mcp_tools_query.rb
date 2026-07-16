module SolidLoop
  module Admin
    class McpToolsQuery < BaseQuery
      def initialize(params, scope: SolidLoop::McpTool.order(created_at: :desc))
        super
      end

      def call
        filtered = scope
        filtered = filtered.where(name: name) if name
        filtered = filtered.where(mcp_session_id: mcp_session_id) if mcp_session_id
        filtered
      end

      private

      def name
        present_param(:name)
      end

      def mcp_session_id
        present_param(:mcp_session_id)
      end
    end
  end
end
