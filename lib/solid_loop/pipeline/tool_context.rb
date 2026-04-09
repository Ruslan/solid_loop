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

      def initialize(tool_call_id:)
        @tool_call_id = tool_call_id
        @metadata = {}
      end

      def loop_active?
        # Tool execution can continue even if the loop is pausing, as it completes the current step.
        # But if it's explicitly cancelled/failed we might want to stop. For tools, usually we finish.
        # Mirroring LlmCompletionJob, we might just check if it's not completed/failed (though paused is okay to finish tool).
        # Actually in ToolExecutionJob we didn't check for loop_active? so we'll just return true by default,
        # or we can check loop status if needed.
        return true unless @loop
        !(@loop.completed? || @loop.failed? || @loop.paused?)
      end
    end
  end
end
