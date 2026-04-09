module SolidLoop
  class Pipeline
    class Context
      # Inputs
      attr_accessor :loop, :agent, :model_config
      attr_accessor :messages # ActiveRecord relation
      attr_accessor :payload  # The hash that will be sent to the LLM (messages, tools, model, etc)
      attr_accessor :triggering_message

      # Working state
      attr_accessor :messages_text_for_token_estimation
      attr_accessor :event
      attr_accessor :assistant_message
      attr_accessor :request_started_at, :first_token_at, :content_started_at, :last_ui_update_at
      attr_accessor :aggregator
      attr_accessor :log_buffer, :debug_output
      attr_accessor :timings

      # Results
      attr_accessor :duration
      attr_accessor :request_url
      attr_accessor :response # Faraday response object
      attr_accessor :normalized_data # Data normalized by the dialect
      attr_accessor :exception
      attr_accessor :detected_reasoning_field
      attr_accessor :metadata # Hash for middlewares to share custom state

      def initialize(loop_id:)
        @loop = SolidLoop::Loop.find(loop_id)
        @metadata = {}
        @payload = {}
      end

      def loop_active?
        !(@loop.completed? || @loop.failed? || @loop.paused?)
      end

      def loop_active_fresh?
        @loop.reload
        loop_active?
      end

      # Used by inner layers to record timing precisely
      def mark_request_started!
        @request_started_at = Time.current
      end
    end
  end
end
