# frozen_string_literal: true

module SolidLoop
  # One redaction rule set for everything that persists provider wire detail —
  # wire logs, event payloads AND the error text written onto a loop/message.
  #
  # It lives here rather than inside EventLogging because the two write paths
  # diverged: EventLogging redacted, while ErrorHandling wrote `e.message`
  # verbatim into `loop.error_message`. That is safe for header-auth dialects
  # (open_ai, anthropic) but NOT for Gemini, which carries the API key in the
  # URL query (`?key=…`) — and a Faraday error message embeds the URL, so the
  # key reached `error_message` and from there the admin UI and any host API
  # that surfaces it.
  module Redaction
    module_function

    # Header-form credentials (`Authorization: Bearer …`) and key-bearing query
    # parameters (`?key=…`, `&api_key=…`). Returns a String; nil in => "" out,
    # so callers must guard if they need to preserve nil.
    def redact_credentials(value)
      value.to_s
        .gsub(/(Authorization|x-api-key|api-key):[^\r\n]*/i, "\\1: [REDACTED]")
        .gsub(/([?&](?:key|api_key|api-key)=)[^&\s]*/i, "\\1[REDACTED]")
    end
  end
end
