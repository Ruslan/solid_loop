module SolidLoop
  module Adapters
    class Native
      attr_writer :on_chunk_proc

      def initialize(base_url:, api_token:, payload:, streaming: false, reasoning_strategies: [], dialect: nil, model_name: nil, fallback_messages_text: "", read_timeout: nil, cancellation_check: nil)
        @base_url = base_url
        @api_token = api_token
        @payload = payload
        @streaming = streaming
        @reasoning_strategies = Array(reasoning_strategies)
        @model_name = model_name
        @fallback_messages_text = fallback_messages_text
        # Single coherent read-timeout source: when no explicit
        # read_timeout is passed, fall back to the SAME `default_read_timeout` the
        # lease is derived from — NOT the unrelated LlmCompletionJob::READ_TIMEOUT
        # constant. Previously a configured `default_read_timeout = 60` yielded a
        # 60s-derived lease but a 600s Faraday timeout, so a healthy turn could run
        # ~600s while its lease assumed ~60s (invariant lease > client timeout
        # broken). Reading the config here keeps the derived lease and the actual
        # HTTP timeout coherent.
        @read_timeout = read_timeout || SolidLoop.config.default_read_timeout
        @cancellation_check = cancellation_check

        # Use provided dialect or default to OpenAI
        @dialect = dialect || SolidLoop::Dialects::OpenAi.new

        @log_buffer = StringIO.new
        @debug_buffer = StringIO.new

        @last_ui_update_at = Time.current
        @first_token_at = nil
        @content_started_at = nil
        @aggregator = SolidLoop::SseStreamAggregator.new
      end

      def call
        @request_started_at = Time.current

        @dialect.apply_reasoning_strategies!(@payload[:messages], @reasoning_strategies)
        final_payload = @dialect.respond_to?(:render_payload) ? @dialect.render_payload(@payload) : @payload
        url = build_url

        headers = { "Content-Type" => "application/json" }
        headers.merge!(@dialect.auth_headers(@api_token))

        wire_logger = Logger.new(@log_buffer)
        wire_logger.formatter = proc { |_severity, _datetime, _progname, msg| "#{msg}\n" }

        conn = Faraday.new(url: url) do |f|
          f.options.timeout = @read_timeout
          f.options.open_timeout = 10
          f.response :logger, wire_logger, bodies: { request: true, response: true }, headers: true
          f.adapter Faraday.default_adapter
        end

        caller_thread = Thread.current
        stop_watchdog = false
        _watchdog = build_watchdog(caller_thread, stop_flag: -> { stop_watchdog })

        begin
          @response = conn.post do |req|
            req.headers = headers
            req.body = final_payload.to_json

            if @streaming
              req.options.on_data = proc do |chunk, _overall_received_bytes|
                @debug_buffer.write(chunk)
                @first_token_at ||= Time.current
                data = parse_stream_chunk(chunk)
                emit_chunk_event(data)
              end
            end
          end
        ensure
          stop_watchdog = true
        end

        duration = (Time.current - @request_started_at).to_f
        Rails.logger.info "LLM Request Finished (Duration: #{duration.round(2)}s)"

        # Final aggregation result
        raw_data =
          if @streaming && @aggregator.result.present?
            @aggregator.result
          else
            JSON.parse(@response.body) rescue {}
          end

        # DIALECT IS THE BOSS OF NORMALIZATION
        # We pass fallback strings for token estimation if provider is silent
        normalized_data = @dialect.normalize_response(
          raw_data,
          fallback_text: extract_full_text(raw_data),
          fallback_messages_text: @fallback_messages_text
        )

        {
          response: @response,
          normalized_data: normalized_data,
          duration: duration,
          aggregator: @aggregator,
          log: @log_buffer.string,
          debug_log: @debug_buffer.string
        }
      end

      def build_url
        base = @dialect.completion_url(@base_url)
        if @dialect.is_a?(SolidLoop::Dialects::Gemini)
          method = @streaming ? "streamGenerateContent" : "generateContent"
          "#{base}/#{@model_name}:#{method}?key=#{@api_token}"
        else
          base
        end
      end

      private

      def build_watchdog(target_thread, stop_flag:)
        return nil unless @cancellation_check

        Thread.new do
          until stop_flag.call
            active = begin
              @cancellation_check.call
            rescue StandardError
              true # can't determine status (e.g. test transactions) — assume active
            end
            unless active
              target_thread.raise(SolidLoop::CancellationError, "Loop cancelled during prefill")
              break
            end
            sleep 1
          end
        end
      end

      def extract_full_text(data)
        msg = @dialect.extract_message_data(data)
        msg[:content].to_s + msg[:reasoning].to_s
      end

      def parse_stream_chunk(chunk)
        @aggregator.ingest(chunk)
        data = @dialect.extract_message_data(@aggregator.result)
        if @content_started_at.nil? && (data[:content].present? || data[:tool_calls].any?)
          @content_started_at = Time.current
        end

        data
      end

      def emit_chunk_event(data)
        return unless @streaming
        return if Time.current - @last_ui_update_at < SolidLoop::LlmCompletionJob::HTTP_STREAMING_UPDATE_MODEL_INTERVAL

        metrics = SolidLoop::LlmMetrics.new(
          ttft: (@first_token_at ? (@first_token_at - @request_started_at).to_f : 0.0),
          duration_thinking: ((@content_started_at && @first_token_at) ? (@content_started_at - @first_token_at).to_f : 0.0),
          duration_generation: (Time.current - @request_started_at).to_f,
          tokens_completion: ((data[:content]&.length || 0) + (data[:reasoning]&.length || 0)) / 4
        )

        @on_chunk_proc&.call(data[:content], data[:reasoning], data[:tool_calls], metrics)
        @last_ui_update_at = Time.current
      end
    end
  end
end
