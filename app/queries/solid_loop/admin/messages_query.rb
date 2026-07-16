module SolidLoop
  module Admin
    class MessagesQuery < BaseQuery
      def initialize(params, scope: SolidLoop::Message.order(created_at: :desc))
        super
      end

      def call
        filtered = scope
        filtered = filtered.where(loop_id: loop_id) if loop_id
        filtered = filtered.where(role: role) if role
        filtered = filtered.where.not(tool_call_id: nil) if has_tool_call?
        filtered = filtered.where.not(reasoning_content: [ nil, "" ]) if has_reasoning?
        filtered
      end

      private

      def loop_id
        present_param(:loop_id)
      end

      def role
        value = present_param(:role)
        value if SolidLoop::Message.roles.key?(value)
      end

      def has_tool_call?
        present_param(:has_tool_call) == "1"
      end

      def has_reasoning?
        present_param(:has_reasoning) == "1"
      end
    end
  end
end
