module SolidLoop
  module Admin
    class ToolCallsQuery < BaseQuery
      def initialize(params, scope: SolidLoop::ToolCall.order(created_at: :desc))
        super
      end

      def call
        filtered = scope
        filtered = filtered.joins(:message).where(solid_loop_messages: { loop_id: loop_id }) if loop_id
        filtered = filtered.where(function_name: function_name) if function_name
        filtered = filtered.where(is_success: success) unless success.nil?
        filtered
      end

      private

      def loop_id
        present_param(:loop_id)
      end

      def function_name
        present_param(:function_name)
      end

      def success
        case present_param(:success)
        when "1", "true", "success" then true
        when "0", "false", "failed" then false
        end
      end
    end
  end
end
