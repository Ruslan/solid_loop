module SolidLoop
  class Pipeline
    class ToolContext
      # Inputs
      attr_accessor :tool_call_id

      # Loaded Context
      attr_accessor :tool_call
      attr_accessor :message
      attr_accessor :loop
      attr_accessor :agent
      # Working State
      attr_accessor :result
      attr_accessor :duration
      attr_accessor :is_success
      attr_accessor :exception
      attr_accessor :metadata # Hash for middlewares to share custom state
      attr_accessor :execution_token
      # The per-tool_call lease token this worker claimed. The SECOND
      # fence, alongside execution_token: the canonical completion write
      # re-validates BOTH under the row lock, so a stale worker whose tool lease
      # was revoked by pause/reclaim writes nothing.
      attr_accessor :lease_token

      def initialize(tool_call_id:)
        @tool_call_id = tool_call_id
        @metadata = {}
      end

      def loop_active?
        return true unless @loop
        # Fail closed: a context without a generation token never owns the loop.
        @loop.running? && @execution_token.present? && @loop.execution_token == @execution_token
      end

      def loop_active_fresh?
        @loop.reload
        loop_active?
      end

      def skip_execution!(result:, success: false, duration: 0.0)
        @skip_execution = true
        @result = result
        @is_success = success
        @duration = duration
      end

      def skip_execution?
        @skip_execution == true
      end
    end
  end
end
