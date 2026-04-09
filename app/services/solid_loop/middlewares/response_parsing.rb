# frozen_string_literal: true

module SolidLoop
  module Middlewares
    class ResponseParsing
      def initialize(app)
        @app = app
      end

      def call(env)
        # We always call the inner app first (network). ResponseParsing acts on the way back (Upstream).
        @app.call(env)

        if env.response&.success?
          env.triggering_message&.update!(status: "success")
          process_result(env)
        elsif env.response
          handle_error(env)
        end
        # Exceptions are left to ErrorHandling middleware
      end

      private

      def process_result(env)
        # Use normalized data from the adapter/dialect if available
        data = if env.normalized_data.present?
                 env.normalized_data
               elsif env.agent.streaming?
                 # Fallback for old aggregator usage (should not happen with new Native adapter)
                 SolidLoop::Dialects::OpenAi.new.normalize_response(env.aggregator.result)
               else
                 # Fallback for non-streaming old-style Faraday responses
                 raw_json = JSON.parse(env.response.body) rescue {}
                 SolidLoop::Dialects::OpenAi.new.normalize_response(raw_json)
               end

        content = data[:content]
        reasoning_content = data[:reasoning]
        tool_calls = (data[:tool_calls] || []).dup
        usage = data[:usage] || {}
        metadata = data[:metadata] || {}

        ttft = env.first_token_at ? (env.first_token_at - env.request_started_at).to_f : 0.0
        duration_thinking = if env.content_started_at && env.first_token_at
                              (env.content_started_at - env.first_token_at).to_f
                            else
                              0.0
                            end

        # Calculate duration based on request start
        full_duration = env.duration || (env.request_started_at ? (Time.current - env.request_started_at).to_f : 0.0)

        # usage is already a normalized hash from the dialect
        usage_data = usage

        msg_params = {
          content: content,
          reasoning_content: reasoning_content,
          status: "success",
          tokens_prompt: usage_data[:tokens_prompt],
          tokens_completion: usage_data[:tokens_completion],
          tokens_total: usage_data[:tokens_total],
          tokens_prompt_cached: usage_data[:tokens_prompt_cached],
          tps: usage_data[:tps],
          ttft: ttft,
          duration_thinking: duration_thinking,
          duration_generation: full_duration,
          tool_calls_raw: tool_calls,
          metadata: metadata,
          cost: usage_data[:cost] || 0.0
        }

        if env.assistant_message
          msg_params[:metadata] = (env.assistant_message.metadata || {}).merge(msg_params[:metadata] || {})
          env.assistant_message.update!(msg_params)
          env.assistant_message.broadcast_update
          msg = env.assistant_message
        else
          begin
            msg = env.loop.messages.create!(msg_params.merge(role: "assistant"))
          rescue ActiveRecord::RecordInvalid => e
            Rails.logger.error "Failed to create message: #{e.record.errors.full_messages.join(', ')} Params: #{msg_params}"
            raise e
          end
        end

        counters_to_add = {
          step_count: 1,
          tokens_prompt: msg.tokens_prompt || 0,
          tokens_completion: msg.tokens_completion || 0,
          tokens_total: msg.tokens_total || 0,
          tokens_prompt_cached: msg.tokens_prompt_cached || 0,
          duration_generation: full_duration,
          cost: msg.cost || 0.0
        }.delete_if { |_, v| v == 0 }

        env.loop.class.update_counters(env.loop.id, counters_to_add) if counters_to_add.any?

        if tool_calls&.any?
          process_tool_calls(env, msg, tool_calls)
        else
          env.loop.update!(status: "completed")
        end

        env.agent.on_message_created(msg) if env.agent.respond_to?(:on_message_created)
      end

      def process_tool_calls(env, msg, tool_calls)
        msg.transaction do
          tool_calls.each do |tc|
            begin
              args = JSON.parse(tc.dig("function", "arguments") || "{}")
              msg.tool_calls.create!(
                tool_call_id: tc["id"],
                function_name: tc.dig("function", "name"),
                arguments: args
              )
            rescue JSON::ParserError => e
              error_msg = "Invalid JSON in tool call arguments: #{e.message}. Raw: #{tc.dig('function', 'arguments')}"
              Rails.logger.error error_msg
              env.loop.messages.create!(
                role: "tool",
                tool_call_id: tc["id"],
                content: error_msg,
                status: "success"
              )
            end
          end
        end

        # Only enqueue jobs AFTER the transaction is committed
        msg.tool_calls.each do |atc|
          SolidLoop::ToolExecutionJob.perform_later(atc.id)
        end
      end

      def handle_error(env)
        response = env.response
        status = response.status
        body = response.body.is_a?(Hash) ? response.body.to_json : response.body.to_s
        error_msg = "HTTP #{status}: #{body}"

        is_context_limit = (status == 400) && (
          body.include?("maximum context length") ||
          body.include?("reduce the length of the input messages") ||
          body.include?("context_length_exceeded")
        )

        if is_context_limit
          env.loop.update!(status: "completed", error_message: "Context limit reached: #{error_msg}")
          env.triggering_message&.update!(status: "success")
        else
          env.loop.update!(status: "failed", error_message: error_msg)
          env.triggering_message&.update!(status: "failed", error_message: error_msg)
        end

        env.triggering_message&.broadcast_update

        # Duration fallback
        full_duration = env.duration || (env.request_started_at ? (Time.current - env.request_started_at).to_f : 0.0)

        env.loop.class.update_counters(env.loop.id,
                                       step_count: 1,
                                       duration_generation: full_duration)
      end
    end
  end
end
