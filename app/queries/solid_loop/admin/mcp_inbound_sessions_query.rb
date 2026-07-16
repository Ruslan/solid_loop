module SolidLoop
  module Admin
    class McpInboundSessionsQuery < BaseQuery
      def initialize(params, scope: SolidLoop::McpInboundSession.order(created_at: :desc))
        super
      end

      def call
        filtered = scope
        filtered = filtered.where(server_name: server_name) if server_name
        filtered = filtered.where("session_id ILIKE ?", "%#{session_id}%") if session_id
        filtered = filtered.where("principal ILIKE ?", "%#{principal}%") if principal
        filtered
      end

      private

      def server_name
        present_param(:server_name)
      end

      def session_id
        present_param(:session_id)
      end

      def principal
        present_param(:principal)
      end
    end
  end
end
