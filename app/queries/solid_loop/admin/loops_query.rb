module SolidLoop
  module Admin
    class LoopsQuery < BaseQuery
      def initialize(params, scope: SolidLoop::Loop.order(created_at: :desc))
        super
      end

      def call
        filtered = scope
        filtered = filtered.where(id: normalized_loop_id) if normalized_loop_id
        filtered = filtered.where(status: status) if status
        filtered = filtered.where(agent_class_name: agent_class_name) if agent_class_name
        filtered
      end

      def exact_match
        return unless normalized_loop_id

        SolidLoop::Loop.find_by(id: normalized_loop_id)
      end

      private

      def normalized_loop_id
        @normalized_loop_id ||= present_param(:loop_id)&.delete_prefix("#")
      end

      def status
        value = present_param(:status)
        value if SolidLoop::Loop.statuses.key?(value)
      end

      def agent_class_name
        present_param(:agent_class_name)
      end
    end
  end
end
