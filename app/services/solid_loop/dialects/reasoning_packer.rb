# frozen_string_literal: true

module SolidLoop
  module Dialects
    class ReasoningPacker
      # An empty carry report: no reasoning was sent back with this request.
      NOTHING_CARRIED = { chars: 0, inline_chars: 0 }.freeze

      # Strategies whose wire shape is only valid with the signature the
      # provider issued alongside the reasoning.
      SIGNED_STRATEGIES = %i[gemini_signed anthropic_signed].freeze

      # Applies the configured strategies to a whole message array and reports
      # what the prompt is now carrying. The report is the point: reasoning
      # welded into `content` is charged as prompt tokens on every subsequent
      # turn and compounds, and until it is counted nobody notices. A measured
      # agent loop on Qwen3 was spending 40% of its context window on repacked
      # thoughts the chat template then discarded.
      def self.pack_all(messages, strategies)
        return empty_report unless messages.is_a?(Array)

        strategies = Array(strategies)
        report = empty_report
        messages.each do |msg|
          carried = pack(msg, strategies)
          next if carried[:chars].zero?

          report[:chars]        += carried[:chars]
          report[:inline_chars] += carried[:inline_chars]
          report[:messages]     += 1
        end
        report
      end

      # Packs one message. Returns what it carried, in characters — `chars` is
      # everything sent back in any shape, `inline_chars` only the part welded
      # into `content`, which every provider bills.
      def self.pack(msg, strategies)
        reasoning = msg.delete(:_sl_reasoning)
        signature = msg.delete(:_sl_signature)
        return NOTHING_CARRIED.dup if reasoning.blank?

        # A native strategy only counts as active when it can actually fire.
        # Both signed shapes are rejected by their provider without a valid
        # signature — Anthropic verifies it, Gemini requires it on the part — so
        # an unsigned message falls through to whatever else was configured
        # rather than being sent in a shape that 400s.
        native_fires = strategies.any? { |s| SIGNED_STRATEGIES.include?(s) } && signature.present?

        carried = 0
        inline  = 0

        strategies.each do |strategy|
          case strategy
          when :xml
            # Apply universal fallback ONLY if a native strategy actually fired
            next if native_fires

            apply_xml!(msg, reasoning)
            inline = reasoning.length
            carried = reasoning.length
          when :xml!
            # FORCE XML wrapping regardless of other strategies
            apply_xml!(msg, reasoning)
            inline = reasoning.length
            carried = reasoning.length
          when :gemini_signed
            # An unsigned thought cannot go back to Gemini at all: the signature
            # is what makes the part replayable. Sending the text without it is
            # worse than sending nothing, so drop it.
            next if signature.blank?

            msg[:thought] = reasoning
            msg[:thought_signature] = signature
            carried = reasoning.length
          when :anthropic_signed
            # Anthropic verifies the signature server-side and rejects a
            # thinking block whose signature is missing or does not match.
            next if signature.blank?

            msg[:thinking] = reasoning
            msg[:thinking_signature] = signature
            carried = reasoning.length
          when String
            msg[strategy.to_sym] = reasoning
            carried = reasoning.length
          end
        end

        { chars: carried, inline_chars: inline }
      end

      def self.empty_report
        { chars: 0, inline_chars: 0, messages: 0 }
      end

      def self.apply_xml!(msg, reasoning)
        msg[:content] = "<think>\n#{reasoning}\n</think>\n#{msg[:content]}"
      end
    end
  end
end
