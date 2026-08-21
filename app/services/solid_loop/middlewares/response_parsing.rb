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
        metadata = (data[:metadata] || {}).dup

        # Stamp the model that served this turn onto the message metadata. Prefer
        # the model the provider echoed back in its response (surfaced by the
        # dialect's normalize_response as metadata["model"]) and fall back to the
        # model we requested for this turn (always present via model_config). This
        # is a per-message, immutable record: the same loop may have turns served
        # by different models over its lifetime.
        served_model = metadata["model"].presence || env.model_config&.dig(:model)
        metadata["model"] = served_model if served_model.present?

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
          # The canonical commit is the ONLY place a born-hidden streaming shell
          # becomes visible history. Also correct for the
          # non-streaming path, where we create the assistant row fresh here.
          is_hidden: false,
          tokens_prompt: usage_data[:tokens_prompt],
          tokens_completion: usage_data[:tokens_completion],
          tokens_total: usage_data[:tokens_total],
          # Cached tokens are a SUBSET of the prompt, never more. Clamped at the
          # persistence boundary rather than in one parser because the invariant
          # belongs to the row: a provider that reports the two on different
          # bases (llama.cpp counts `prompt_n` fresh-only) would otherwise store
          # a cache figure larger than the prompt it supposedly came from, and
          # every derived hit-rate would exceed 100%.
          tokens_prompt_cached: usage_data[:tokens_prompt_cached].to_i
            .clamp(0, usage_data[:tokens_prompt].to_i),
          # The provider's own rate wins when it reports one (llama.cpp sends
          # `predicted_per_second`); otherwise derive it here, where the decode
          # window is known. Without this the column stayed 0.0 for every
          # OpenAI/Anthropic/Gemini-dialect turn, so any SQL aggregate over it
          # silently read as "zero throughput" instead of "not measured".
          tps: (usage_data[:tps].to_f.positive? ? usage_data[:tps] : SolidLoop::Message.derive_tps(
            tokens_completion: usage_data[:tokens_completion],
            duration_generation: full_duration,
            ttft: ttft
          )),
          ttft: ttft,
          duration_thinking: duration_thinking,
          duration_generation: full_duration,
          tool_calls_raw: tool_calls,
          metadata: metadata,
          cost: usage_data[:cost] || 0.0
        }

        # If the background heartbeat has LOST the lease (a renew
        # touched 0 rows because the generation rotated away or the reaper
        # reclaimed us), raise BEFORE any canonical write. The with_generation
        # token fence below would also reject a stale commit, but raising here
        # keeps the "no canonical write after a lost lease" contract explicit and
        # surfaces the lost turn to the job's LostLease rescue.
        env.heartbeat&.check!

        # The heartbeat's job ENDS the instant we decide to commit — stop it
        # BEFORE the canonical commit so no renew can race the lease-clear. On the
        # tool-phase success path the commit leaves the loop `running` + same
        # token + lease NULL ("tool phase, not an LLM turn"); a renew firing after
        # that commit but before the outer `ensure` stop would STILL match
        # (running + our token) and re-populate the lease, falsely reclaiming a
        # healthy tool phase. Stopping here removes that window entirely; the outer
        # `ensure` stop remains (idempotent) for every non-commit exit path.
        env.heartbeat&.stop

        # Every generation-owned write (turn persistence, message states,
        # counters, tool-call rows and their successor-job enqueues) happens
        # under the loop row lock AFTER re-validating that this generation
        # still owns the loop. A stale worker performs zero mutations.
        msg = nil
        owned = env.loop.with_generation(env.execution_token) do
          # The canonical commit ends the in-flight LLM turn: clear the lease so
          # the loop leaves the reclaimable LLM-turn state. In the tool-phase
          # branch below the loop stays `running` but with lease NULL (= "tool
          # phase, not an LLM turn"); terminal/queued branches re-clear it too.
          env.loop.update!(lease_expires_at: nil) if env.loop.lease_expires_at.present?

          env.triggering_message&.update!(status: "success")

          if env.assistant_message
            msg_params[:metadata] = (env.assistant_message.metadata || {}).merge(msg_params[:metadata] || {})
            env.assistant_message.update!(msg_params)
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
          elsif env.loop.pending_user_messages.exists?
            # Steering that arrived while this final (no-tool-call) request was in
            # flight is a hidden, still-pending user message. Completing here would
            # strand it forever. Instead requeue for another turn — the next
            # MessageBuilding#build_messages drains and delivers it. Ownership is
            # already validated under the held lock, and the enqueue commits inside
            # this same transaction (a failed enqueue rolls the requeue back).
            env.loop.update!(status: :queued, execution_token: nil, lease_expires_at: nil)
            SolidLoop.enqueue!(SolidLoop::LlmCompletionJob, env.loop.id)
          else
            # Ownership is already validated under the held lock.
            env.loop.update!(status: :completed, execution_token: nil, lease_expires_at: nil)
          end
        end
        return unless owned

        env.assistant_message&.broadcast_update

        env.agent.on_message_created(msg) if env.agent.respond_to?(:on_message_created)

        if env.loop.observe_enabled?
          if defined?(Turbo::StreamsChannel)
            SolidLoop::ObserveBroadcastJob.perform_later(msg.id)
          else
            Rails.logger.warn(
              "[SolidLoop] observe_enabled is on for loop #{env.loop.id} but turbo-rails is not " \
              "available; skipping live broadcast. Add `turbo-rails` to your host application to " \
              "enable live observation of agent loops."
            )
          end
        end
      end

      def process_tool_calls(env, msg, tool_calls)
        invalid_tool_calls = []

        # Persistence and successor-job dispatch commit atomically: the
        # enqueue happens INSIDE the same transaction as the tool-call rows
        # (SolidLoop requires a same-database transactional job backend), so a
        # crash or rollback leaves neither the state change nor a dangling job.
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
              error_msg = build_invalid_tool_call_message(tc, e)
              Rails.logger.error error_msg
              env.loop.messages.create!(
                role: "tool",
                tool_call_id: tc["id"],
                content: error_msg,
                status: "success"
              )
              invalid_tool_calls << tc
            end
          end

          persisted_tool_calls = msg.tool_calls.ordered.to_a

          # Parallel (default): enqueue every call in the turn so workers run
          # them concurrently. Sequential: enqueue only the first;
          # ResponseCreation chains the next one after each result lands.
          calls_to_dispatch =
            if env.agent.sequential_tool_calls?
              persisted_tool_calls.first(1)
            else
              persisted_tool_calls
            end

          calls_to_dispatch.each do |tool_call|
            SolidLoop.enqueue!(SolidLoop::ToolExecutionJob, tool_call.id, env.execution_token)
          end

          if persisted_tool_calls.empty? && invalid_tool_calls.any?
            transitioned = env.loop.transition_status(
              from: :running,
              to: :queued,
              expected_execution_token: env.execution_token,
              execution_token: nil,
              lease_expires_at: nil
            )
            SolidLoop.enqueue!(SolidLoop::LlmCompletionJob, env.loop.id) if transitioned
          end
        end
      end

      def build_invalid_tool_call_message(tc, error)
        function_name = tc.dig("function", "name") || "unknown_tool"
        raw_arguments = tc.dig("function", "arguments").to_s
        pointer = json_error_pointer(raw_arguments, error)

        <<~MSG.strip
          Tool call rejected: `#{function_name}`

          I could not use this tool because its arguments were not valid JSON.
          Please send the same tool call again with valid JSON only.

          What went wrong: #{error.message}
          Raw arguments:
          #{raw_arguments.presence || "(empty)"}
          #{pointer}
        MSG
      end

      def json_error_pointer(raw_arguments, error)
        return nil if raw_arguments.blank?

        offset = error.message[/column (\d+)/, 1]&.to_i
        return nil unless offset && offset > 0

        "#{' ' * (offset - 1)}^"
      end

      # Cap for the failing-response body slice that lands in error_message and
      # the persisted Event, so a runaway provider error page can't bloat rows.
      MAX_ERROR_BODY = 8_192

      def handle_error(env)
        response = env.response
        status = response.status
        body = error_response_body(env, response)

        # Expose the failing response envelope so EventLogging can persist the
        # provider's status/headers/body in the wire-log Event (undebuggable
        # otherwise — especially streaming, where response.body is drained).
        env.error_status = status
        env.error_headers = safe_response_headers(response)
        env.error_body = body

        error_msg = SolidLoop::Redaction.redact_credentials("HTTP #{status}: #{body}")

        is_context_limit = (status == 400) && (
          body.include?("maximum context length") ||
          body.include?("reduce the length of the input messages") ||
          body.include?("context_length_exceeded")
        )

        # Duration fallback
        full_duration = env.duration || (env.request_started_at ? (Time.current - env.request_started_at).to_f : 0.0)

        # Message state and counters are generation-owned: they run inside the
        # status CAS (under the loop lock), so a stale worker whose token lost
        # performs zero mutations.
        transitioned =
          if is_context_limit
            env.loop.transition_status(
              from: :running,
              to: :completed,
              expected_execution_token: env.execution_token,
              error_message: "Context limit reached: #{error_msg}",
              execution_token: nil,
              lease_expires_at: nil
            ) do
              env.triggering_message&.update!(status: "success")
              env.loop.class.update_counters(env.loop.id, step_count: 1, duration_generation: full_duration)
            end
          else
            env.loop.transition_status(
              from: :running,
              to: :failed,
              expected_execution_token: env.execution_token,
              error_message: error_msg,
              execution_token: nil,
              lease_expires_at: nil
            ) do
              env.triggering_message&.update!(status: "failed", error_message: error_msg)
              env.loop.class.update_counters(env.loop.id, step_count: 1, duration_generation: full_duration)
            end
          end

        env.triggering_message&.broadcast_update if transitioned
      end

      # Faraday's non-2xx response body is usually intact for sync calls, but a
      # streaming request drains it through on_data into env.debug_output,
      # leaving response.body empty (this is the "HTTP 403: " with-nothing-after
      # bug). Fall back to the raw stream buffer so the provider's error text is
      # never lost. Bounded to MAX_ERROR_BODY.
      def error_response_body(env, response)
        raw = response.body.is_a?(Hash) ? response.body.to_json : response.body.to_s
        raw = env.debug_output.string.to_s if raw.blank? && env.debug_output
        raw = raw.to_s
        raw.length > MAX_ERROR_BODY ? "#{raw[0, MAX_ERROR_BODY]}… (truncated)" : raw
      end

      # Provider response headers are exactly what we need for debugging (rate
      # limits, request ids, cf-ray, etc.), but we still scrub credential-ish
      # ones defensively so nothing sensitive is echoed back into a persisted row.
      def safe_response_headers(response)
        headers = response.respond_to?(:headers) ? response.headers : nil
        return {} if headers.blank?

        headers.to_h.each_with_object({}) do |(key, value), acc|
          acc[key] = key.to_s.match?(/\A(authorization|x-api-key|api-key)\z/i) ? "[REDACTED]" : value
        end
      end
    end
  end
end
