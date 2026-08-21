module SolidLoop
  module Adapters
    class Native
      attr_writer :on_chunk_proc

      def initialize(base_url:, api_token:, payload:, streaming: false, reasoning_strategies: nil, dialect: nil, model_name: nil, fallback_messages_text: "", read_timeout: nil, cancellation_check: nil)
        @base_url = base_url
        @api_token = api_token
        @payload = payload
        @streaming = streaming
        # nil is meaningful and must survive: it means "let the dialect choose",
        # which is not the same as [] ("send no reasoning back").
        @reasoning_strategies = reasoning_strategies.nil? ? nil : Array(reasoning_strategies)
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
        # Latched true the moment a chunk is handed to the caller; forbids retry
        # from then on (see emit_chunk_event / retry_allowed?).
        @emitted_to_caller = false
        @aggregator = SolidLoop::SseStreamAggregator.new
      end

      def call
        reasoning_carried = @dialect.apply_reasoning_strategies!(@payload[:messages], @reasoning_strategies)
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

        attempt = 0
        loop do
          attempt += 1
          # Per-attempt reset, so ttft/duration and the aggregated stream describe
          # the attempt that actually produced the answer, not the discarded ones.
          # Retries themselves stay visible in the wire log.
          reset_attempt_state!

          transient = nil
          begin
            post_once(conn, headers, final_payload)
            transient = retry_after_seconds(@response) if retryable_response?(@response)
          rescue Faraday::ConnectionFailed => e
            # The connection never established, so no bytes reached the caller and
            # the request provably did not execute — safe to repeat. A
            # Faraday::TimeoutError is deliberately NOT caught: we already waited
            # the full read_timeout, the request may well have been served, and
            # repeating it would multiply the turn's wall clock.
            raise e unless retry_allowed?(attempt)

            @log_buffer.puts("retry: attempt #{attempt} failed with #{e.class}: #{e.message}")
            wait_before_retry(backoff_delay(attempt))
            next
          end

          break unless transient
          break unless retry_allowed?(attempt)

          @log_buffer.puts(
            "retry: attempt #{attempt} got HTTP #{@response.status}" \
            "#{transient == :backoff ? '' : " (Retry-After: #{transient}s)"}"
          )
          wait_before_retry(transient == :backoff ? backoff_delay(attempt) : transient)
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

        annotate_reasoning_carry!(normalized_data, reasoning_carried)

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

      # Records what this request's prompt spent on reasoning from earlier turns,
      # so the cost is a number on the message rather than something a host has
      # to reconstruct from message lengths after the fact. `inline_chars` is the
      # part welded into `content` — the part every provider bills.
      def annotate_reasoning_carry!(normalized_data, carried)
        return unless normalized_data.is_a?(Hash) && carried.is_a?(Hash)
        return if carried[:chars].to_i.zero?

        normalized_data[:metadata] = (normalized_data[:metadata] || {}).merge(
          "reasoning_carried" => {
            "messages" => carried[:messages].to_i,
            "chars" => carried[:chars].to_i,
            "inline_chars" => carried[:inline_chars].to_i,
            "tokens_est" => carried[:chars].to_i / 4
          }
        )
      end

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
        # The retry gate: once a chunk has reached the caller, the assistant
        # message shell already holds partial content and re-sending would
        # concatenate two generations. Set at the exact call site, not merely on
        # "bytes arrived" — a streamed ERROR body arrives as bytes but never
        # reaches the caller, and that case must stay retryable.
        @emitted_to_caller = true
        @last_ui_update_at = Time.current
      end

      def post_once(conn, headers, final_payload)
        caller_thread = Thread.current
        stop_watchdog = false
        _watchdog = build_watchdog(caller_thread, stop_flag: -> { stop_watchdog })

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

      # Everything an attempt accumulates, cleared so a retry starts from zero.
      # @emitted_to_caller is NOT reset — it is the irreversible "the shell has
      # been written to" latch that forbids any further retry.
      def reset_attempt_state!
        @request_started_at = Time.current
        @first_token_at     = nil
        @content_started_at = nil
        @last_ui_update_at  = Time.current
        @aggregator         = SolidLoop::SseStreamAggregator.new
        @debug_buffer       = StringIO.new
        @response           = nil
      end

      def retry_allowed?(attempt)
        return false if @emitted_to_caller

        attempt <= SolidLoop.config.llm_retries
      end

      def retryable_response?(response)
        response && SolidLoop.config.llm_retry_statuses.include?(response.status)
      end

      # The provider's own instruction, capped — or :backoff to fall back to the
      # exponential curve. Accepts both RFC 9110 forms: delta-seconds and an
      # HTTP-date.
      def retry_after_seconds(response)
        raw = response.headers&.[]("retry-after") || response.headers&.[]("Retry-After")
        return :backoff if raw.blank?

        seconds =
          if raw.to_s.strip.match?(/\A\d+(\.\d+)?\z/)
            raw.to_f
          else
            begin
              (Time.httpdate(raw.to_s) - Time.current).to_f
            rescue ArgumentError
              nil
            end
          end

        return :backoff if seconds.nil?

        [ [ seconds, 0.0 ].max, SolidLoop.config.llm_retry_max_delay ].min
      end

      def backoff_delay(attempt)
        delay = SolidLoop.config.llm_retry_base_delay * (2**(attempt - 1))
        [ delay, SolidLoop.config.llm_retry_max_delay ].min
      end

      # Waits in short slices so a pause/stop issued during the backoff is
      # honored within a second rather than after the full delay — the same
      # cancellation contract the in-flight watchdog provides.
      def wait_before_retry(seconds)
        deadline = Time.current + seconds.to_f
        while Time.current < deadline
          if @cancellation_check
            active = begin
              @cancellation_check.call
            rescue StandardError
              true # can't determine status (e.g. test transactions) — assume active
            end
            raise SolidLoop::CancellationError, "Loop cancelled during retry backoff" unless active
          end
          sleep([ 0.25, deadline - Time.current ].min)
        end
      end
    end
  end
end
