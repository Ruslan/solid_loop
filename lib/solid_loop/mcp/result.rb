module SolidLoop
  module Mcp
    Result = Struct.new(
      :body,         # JSON-RPC response Hash (result or error envelope)
      :session_id,   # set by `initialize`; echoed back otherwise; nil => stateless
      :raw_request,  # exact envelope sent   — recorded to wire logs / Events
      :raw_response, # exact envelope received — recorded to wire logs / Events
      :status,       # transport status code (HTTP status or synthetic 200/500)
      :stderr,       # optional transport diagnostics for the wire log (stdio stderr)
      keyword_init: true
    )
  end
end
