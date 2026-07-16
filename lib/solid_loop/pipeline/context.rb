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
      # Captured (non-2xx) failing-response envelope so the wire-log Event can
      # persist status/headers/body even when the streaming adapter has already
      # drained response.body via on_data.
      attr_accessor :error_status, :error_headers, :error_body
      attr_accessor :normalized_data # Data normalized by the dialect
      attr_accessor :exception
      attr_accessor :detected_reasoning_field
      attr_accessor :metadata # Hash for middlewares to share custom state
      attr_accessor :execution_token
      # The background lease renewer for THIS turn. ResponseParsing
      # (and any other canonical-write site) calls `heartbeat&.check!` before
      # committing, so a worker whose lease was lost mid-stream raises
      # SolidLoop::LostLease instead of writing a turn it no longer owns.
      attr_accessor :heartbeat

      def initialize(loop_id:, execution_token: nil)
        @loop = SolidLoop::Loop.find(loop_id)
        @execution_token = execution_token
        @metadata = {}
        @payload = {}
      end

      def loop_active?
        # Fail closed: a context without a generation token never owns the loop.
        @loop.running? && @execution_token.present? && @loop.execution_token == @execution_token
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
