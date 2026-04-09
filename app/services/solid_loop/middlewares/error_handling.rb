module SolidLoop
  module Middlewares
    class ErrorHandling
      def initialize(app)
        @app = app
      end

      GRACEFUL_ERRORS = [
        SolidLoop::CancellationError,
        SolidLoop::McpError,
        Faraday::Error,
        JSON::ParserError
      ].freeze

      def call(env)
        begin
          @app.call(env)
          # Only raise the exception if one of the inner middlewares caught it but didn't re-raise
          # (although inner layers shouldn't rescue unless they fully handle it, some might put it in env.exception)
          raise env.exception if env.exception
        rescue StandardError => e
          raise e unless graceful_error?(e)
          handle_exception(env, e)
        end
      end

      private

      def graceful_error?(e)
        GRACEFUL_ERRORS.any? { |klass| e.is_a?(klass) }
      end

      def handle_exception(env, e)
        error_msg = "#{e.class}: #{e.message}"
        Rails.logger.error "ERROR IN MIDDLEWARE CHAIN: #{error_msg}\n#{e.backtrace.take(10).join("\n")}"

        if e.is_a?(SolidLoop::CancellationError)
          Rails.logger.info "Stream cancelled: #{e.message}"
          env.triggering_message&.update!(status: "success")

          if env.assistant_message
            env.assistant_message.update!(status: "success")
            env.assistant_message.broadcast_update
          end
          return
        end

        Rails.logger.error "LLM Job Failed with Exception: #{error_msg}"
        env.loop.update!(status: "failed", error_message: error_msg)

        if env.triggering_message
          env.triggering_message.update!(status: "failed", error_message: error_msg)
          env.triggering_message.broadcast_update
        end

        if env.assistant_message
          env.assistant_message.update!(status: "failed", error_message: error_msg)
          env.assistant_message.broadcast_update
        end

        # Capture duration up to this point
        if env.request_started_at
          duration = (Time.current - env.request_started_at).to_f
          env.loop.increment!(:duration_generation, duration)
        end

        # We don't re-raise here because ActiveJob would just retry it endlessly.
        # We mark the loop as failed in DB, which is the correct business behavior.
        # But we DO put it in env so outer layers (like Tests) can inspect it
        env.exception = e
      end
    end
  end
end
