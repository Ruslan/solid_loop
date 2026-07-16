module SolidLoop
  module Admin
    class EventsQuery < BaseQuery
      def initialize(params, scope: SolidLoop::Event.order(created_at: :desc))
        super
      end

      def call
        filtered = scope
        filtered = filtered.where(loop_id: loop_id) if loop_id
        filtered = filtered.where(name: name) if name
        filtered = filtered.where(eventable_type: eventable_type) if eventable_type
        filtered
      end

      private

      def loop_id
        present_param(:loop_id)
      end

      def name
        present_param(:name)
      end

      def eventable_type
        present_param(:eventable_type)
      end
    end
  end
end
