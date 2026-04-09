# frozen_string_literal: true

module SolidLoop
  module Dialects
    class ReasoningPacker
      def self.pack(msg, strategies)
        reasoning = msg.delete(:_sl_reasoning)
        signature = msg.delete(:_sl_signature)
        return if reasoning.blank?

        # 1. Determine if we have any native/specific strategies present in the array
        # Excluding XML and string-based fields
        has_native_strategy = strategies.any? { |s| s == :gemini_signed }

        strategies.each do |strategy|
          case strategy
          when :xml
            # Apply universal fallback ONLY if no native strategy is active
            apply_xml!(msg, reasoning) unless has_native_strategy
          when :xml!
            # FORCE XML wrapping regardless of other strategies
            apply_xml!(msg, reasoning)
          when :gemini_signed
            msg[:thought] = reasoning
            msg[:thought_signature] = signature if signature.present?
          when String
            msg[strategy.to_sym] = reasoning
          end
        end
      end

      def self.apply_xml!(msg, reasoning)
        msg[:content] = "<think>\n#{reasoning}\n</think>\n#{msg[:content]}"
      end
    end
  end
end
