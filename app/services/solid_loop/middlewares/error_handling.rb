module SolidLoop
  module Middlewares
    class ErrorHandling
      def initialize(app)
        @app = app
      end

      GRACEFUL_ERRORS = [
        SolidLoop::CancellationError,
        SolidLoop::LimitExceededError,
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
        # Redacted BEFORE it is persisted: `loop.error_message` is surfaced in the
        # admin UI and by hosts' own APIs, and a Faraday error message embeds the
        # request URL — which carries the API key for the Gemini dialect
        # (`?key=…`). Same rule set as the wire log. See SolidLoop::Redaction.
        error_msg = SolidLoop::Redaction.redact_credentials("#{e.class}: #{e.message}")
        Rails.logger.error "ERROR IN MIDDLEWARE CHAIN: #{error_msg}\n#{e.backtrace.take(10).join("\n")}"

        if e.is_a?(SolidLoop::CancellationError)
          # Deliberately NOT token-fenced: cancellation fires precisely when
          # this generation lost the token (pause/stop), and it only finalizes
          # the messages this attempt itself created/owns.
          Rails.logger.info "Stream cancelled: #{e.message}"
          env.triggering_message&.update!(status: "success")

          if env.assistant_message
            # Born-hidden shell protocol: a cancelled/force-stopped partial is
            # NOT a canonical turn — mark it failed + keep it hidden (partial
            # content preserved for audit), never `success`. MessageBuilding's
            # `is_hidden: false` filter then excludes it from a retried turn's
            # payload, so we never resend a partial as history.
            env.assistant_message.update!(status: "failed", is_hidden: true)
            env.assistant_message.broadcast_update
          end
          return
        end

        if e.is_a?(SolidLoop::LimitExceededError)
          Rails.logger.info "Limit exceeded: #{e.message}"
          env.loop.transition_status(
            from: :running,
            to: :paused,
            expected_execution_token: env.execution_token,
            error_message: error_msg,
            execution_token: nil,
            lease_expires_at: nil
          )
          return
        end

        Rails.logger.error "LLM Job Failed with Exception: #{error_msg}"

        # Message states and counters are generation-owned: they run inside
        # the status CAS (under the loop lock), so a stale worker whose token
        # already lost performs zero mutations against the current run.
        transitioned = env.loop.transition_status(
          from: :running,
          to: :failed,
          expected_execution_token: env.execution_token,
          error_message: error_msg,
          execution_token: nil,
          lease_expires_at: nil
        ) do
          env.triggering_message&.update!(status: "failed", error_message: error_msg)
          # Keep any failed processing shell hidden (born-hidden protocol) so a
          # partial never re-enters a retried turn's payload as history.
          env.assistant_message&.update!(status: "failed", error_message: error_msg, is_hidden: true)

          # Capture duration up to this point
          if env.request_started_at
            duration = (Time.current - env.request_started_at).to_f
            env.loop.increment!(:duration_generation, duration)
          end
        end

        if transitioned
          env.triggering_message&.broadcast_update
          env.assistant_message&.broadcast_update
        end

        # We don't re-raise here because ActiveJob would just retry it endlessly.
        # We mark the loop as failed in DB, which is the correct business behavior.
        # But we DO put it in env so outer layers (like Tests) can inspect it
        env.exception = e
      end
    end
  end
end
