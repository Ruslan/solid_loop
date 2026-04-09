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

        detailed_log = env.log_buffer.string.gsub(/Authorization: .*?$/i, "Authorization: [REDACTED]")
        detailed_log += "--- Stream/Raw Data ---\n#{env.debug_output.string}\n"

        response_data = if env.agent.streaming?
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
          url: env.request_url || env.event.url,
          response_data: response_data.merge(error: env.exception&.message).compact,
          log: detailed_log,
          duration: env.duration || (Time.current - env.request_started_at).to_f
        )
        env.event.save!
      end
    end
  end
end
