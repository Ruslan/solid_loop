module SolidLoop
  module Admin
    class McpSessionsQuery < BaseQuery
      def initialize(params, scope: SolidLoop::McpSession.order(created_at: :desc))
        super
      end

      def call
        filtered = scope
        filtered = filtered.where(mcp_name: mcp_name) if mcp_name
        filtered = filtered.where("session_id ILIKE ?", "%#{session_id}%") if session_id
        filtered
      end

      private

      def mcp_name
        present_param(:mcp_name)
      end

      def session_id
        present_param(:session_id)
      end
    end
  end
end
