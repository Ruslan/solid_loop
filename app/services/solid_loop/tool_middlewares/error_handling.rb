module SolidLoop
  module ToolMiddlewares
    class ErrorHandling
      def initialize(app)
        @app = app
      end

      def call(env)
        begin
          @app.call(env)
          # Re-raise if exception was caught by inner layer but left in env
          raise env.exception if env.exception
        rescue StandardError => e
          handle_exception(env, e)
        end
      end

      private

      def handle_exception(env, e)
        return if e.is_a?(SolidLoop::CancellationError)

        error_msg = "#{e.class}: #{e.message}"
        Rails.logger.error "Tool Execution Failed: #{error_msg}\n#{e.backtrace.take(10).join("\n")}"

        env.tool_call&.update!(is_success: false, error_message: error_msg)
        env.loop&.update!(status: "failed", error_message: error_msg)

        env.exception = e
        raise e
      end
    end
  end
end
