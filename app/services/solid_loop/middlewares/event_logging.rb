module SolidLoop
  module Middlewares
    class EventLogging
      def initialize(app)
        @app = app
      end

      def call(env)
        headers = { "Content-Type" => "application/json" }
        headers["Authorization"] = "Bearer #{env.model_config[:api_token]}" if env.model_config[:api_token].present?

        safe_headers = headers.dup
        safe_headers["Authorization"] = "[REDACTED]" if safe_headers.key?("Authorization")

        env.event = SolidLoop::Event.new(
          eventable: env.triggering_message || env.loop,
          loop_id: env.loop.id,
          message_id: env.triggering_message&.id,
          name: "llm_completion",
          http_method: "POST",
          url: env.model_config[:base_url].to_s,
          request_data: env.payload,
          headers: safe_headers,
          log: "Requesting LLM (#{env.agent.streaming? ? 'Streaming' : 'Sync'})..."
        )

        # We save before request if configured for slow models debugging
        env.event.save! if SolidLoop::LlmCompletionJob::EVENTS_SAVE_BEFORE_REQUEST

        # Set up log buffers for the network layer to use
        env.log_buffer ||= StringIO.new
        env.debug_output ||= StringIO.new

        begin
          env.mark_request_started!
          @app.call(env)
        ensure
          finalize_event(env)
        end
      end

      private

      def finalize_event(env)
        return unless env.event

        eventable = env.assistant_message || env.triggering_message || env.loop

        detailed_log = env.log_buffer.string
        detailed_log += "--- Stream/Raw Data ---\n#{env.debug_output.string}\n"
        detailed_log = redact_credentials(detailed_log)

        # $! surfaces a connection/timeout error that is still propagating up to
        # ErrorHandling (which sets env.exception only afterwards), so the Event
        # captures the raw transport failure too — not just LLM HTTP errors.
        raised = env.exception || $!
        error_message = raised&.message
        error_message = "#{raised.class}: #{error_message}" if raised && !env.exception
        error_message = redact_credentials(error_message) if error_message

        response_data =
          if env.error_status
            # Failing (non-2xx) response: persist the provider's status, headers
            # and (redacted) body so the failure is debuggable in the admin.
            # This is the wire-log gap for LLM HTTP errors — mirrors what the MCP
            # path records for its request/response envelopes.
            {
              http_status: env.error_status,
              response_headers: env.error_headers || {},
              response_body: redact_credentials(env.error_body.to_s)
            }
          elsif env.agent.streaming?
            env.aggregator&.result || {}
          else
            begin
              env.response ? JSON.parse(env.response.body) : {}
            rescue => _
              { error: "Failed to parse body" }
            end
          end

        env.event.assign_attributes(
          eventable: eventable,
          message_id: eventable.is_a?(SolidLoop::Message) ? eventable.id : env.event.message_id,
          url: redact_credentials(env.request_url || env.event.url),
          response_data: response_data.merge(error: error_message).compact,
          log: detailed_log,
          duration: env.duration || (Time.current - env.request_started_at).to_f
        )
        env.event.save!
      end

      # Shared with Middlewares::ErrorHandling so the wire log and the persisted
      # error text obey the SAME rules. See SolidLoop::Redaction.
      def redact_credentials(value)
        SolidLoop::Redaction.redact_credentials(value)
      end
    end
  end
end
