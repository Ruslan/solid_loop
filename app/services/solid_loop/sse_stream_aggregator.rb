require "event_stream_parser"

module SolidLoop
  class SseStreamAggregator
    attr_reader :result

    def initialize
      @result = {}
      @done = false
      @parser = EventStreamParser::Parser.new
    end

    def ingest(chunk)
      return if chunk.blank?

      # The block must be passed to feed in event_stream_parser v1.x
      @parser.feed(chunk) do |type, data, id, reconnection_time|
        process_event(type, data)
      end
    end

    CONCAT_KEYS = %w[content arguments reasoning_content reasoning thought].freeze

    def done?
      return true if @done
      choices = @result["choices"] || []
      return false if choices.empty?

      choices.any? { |c| c["finish_reason"].present? }
    end

    private

    def process_event(type, data)
      return if data.blank?

      if data == "[DONE]"
        @done = true
        return
      end

      begin
        json_data = JSON.parse(data)
        @result = deep_merge_sse(@result, json_data)
      rescue JSON::ParserError
        # Ignore partial or invalid JSON payloads
      end
    end

    def deep_merge_sse(target, source)
      source.each do |key, value|
        next if value.nil?

        target_key = (key == "delta") ? "message" : key

        if target[target_key].is_a?(Hash) && value.is_a?(Hash)
          deep_merge_sse(target[target_key], value)
        elsif target[target_key].is_a?(Array) && value.is_a?(Array)
          target[target_key] = merge_arrays(target[target_key], value)
        elsif target[target_key].is_a?(String) && value.is_a?(String)
          if CONCAT_KEYS.include?(target_key)
            target[target_key] += value
          else
            target[target_key] = value
          end
        else
          target[target_key] = deep_clone_and_map_sse(value)
        end
      end
      target
    end

    def deep_clone_and_map_sse(value)
      if value.is_a?(Hash)
        new_hash = {}
        value.each do |k, v|
          nk = (k == "delta") ? "message" : k
          new_hash[nk] = deep_clone_and_map_sse(v)
        end
        new_hash
      elsif value.is_a?(Array)
        value.map { |v| deep_clone_and_map_sse(v) }
      else
        value
      end
    end

    def merge_arrays(target_arr, source_arr)
      if source_arr.all? { |el| el.is_a?(Hash) && el["index"].is_a?(Integer) }
        source_arr.each do |source_el|
          idx = source_el["index"]
          target_el = target_arr.find { |el| el["index"] == idx }
          if target_el
            deep_merge_sse(target_el, source_el)
          else
            target_arr << deep_clone_and_map_sse(source_el)
          end
        end
        target_arr.sort_by { |el| el["index"] }
      else
        source_arr
      end
    end
  end
end
