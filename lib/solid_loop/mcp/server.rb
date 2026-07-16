module SolidLoop
  module Mcp
    # Mountable Rack endpoint serving ONE toolset to external MCP clients over
    # Streamable HTTP — the mirror image of HttpTransport over the same port.
    # The POST body goes straight into Toolset#deliver, the exact method the
    # in-process agent path calls, so local and remote behavior cannot drift.
    # See docs/decisions/mcp-server.md.
    #
    #   # config/routes.rb (host app)
    #   mount SolidLoop::Mcp.server(RpcTools, auth: McpAuth.new) => "/rpc"
    #
    # Fail-closed: auth: is required at construction. The authorizer is any
    # object responding to call(token, request) -> principal | nil; nil means
    # 401 with an empty body. The returned principal is normalized via
    # Mcp::Principal.wrap (a bare value becomes both key and label; an object
    # with #key/#label separates identity from display) and the raw value
    # becomes CallContext#principal for every tool handler.
    #
    # Principal binding: the session row records the principal's stable KEY and
    # every in-session POST/DELETE lookup is scoped to (mount, session_id,
    # principal_key). A different valid principal who obtains another caller's
    # session_id therefore cannot use or terminate it (404, as for any unknown
    # session). Two mounts of the same toolset class are separated by mount:.
    #
    # Sessions: every initialize creates a McpInboundSession row (honoring the
    # toolset's on_initialize minting, else a UUID) returned in Mcp-Session-Id.
    # Every other request must carry that header — 400 without it, 404 for an
    # unknown or terminated session. DELETE terminates the session but keeps
    # the row: a client must not be able to erase its own audit trail. Every
    # request that reaches a session writes a SolidLoop::Event (loop-less,
    # eventable = the session) with the JSON-RPC envelopes and a wire log.
    #
    # Protocol scope is deliberately narrow (see the decision doc): single
    # JSON-RPC request per POST, notifications -> 202, no SSE (GET -> 405),
    # no batching (-32600). Errors raised inside tool handlers become isError
    # results in Toolset#deliver; anything else propagates — internal bugs
    # must surface, not dissolve into JSON-RPC envelopes.
    class Server
      ALLOWED_METHODS = %w[POST DELETE].freeze

      def initialize(toolset, auth:, mount: nil)
        unless auth.respond_to?(:call)
          raise ArgumentError,
                "SolidLoop::Mcp.server requires auth: responding to " \
                "call(token, request) -> principal | nil (see docs/decisions/mcp-server.md)"
        end

        @toolset = toolset.is_a?(Class) ? toolset.new : toolset
        @auth    = auth
        @mount   = mount&.to_s
      end

      def call(env)
        request = ActionDispatch::Request.new(env)

        # 405 before auth: it reveals nothing and keeps method probes away
        # from the authorizer. Everything else authenticates first.
        return method_not_allowed unless ALLOWED_METHODS.include?(request.request_method)

        authorized = @auth.call(bearer_token(request), request)
        # Deny on any falsey return, not just nil: the contract is truthy principal
        # => allow. A contract-violating `false` must never authenticate (it would
        # otherwise mint a "false"-keyed session shared by every such caller).
        return unauthorized unless authorized
        principal = Principal.wrap(authorized)

        if request.request_method == "DELETE"
          handle_delete(request, principal)
        else
          handle_post(request, principal)
        end
      end

      private

      def handle_post(request, principal)
        payload = JSON.parse(request.body.read)

        return rpc_error(-32600, "Batch requests are not supported") if payload.is_a?(Array)
        return rpc_error(-32600, "Invalid JSON-RPC request") unless valid_jsonrpc?(payload)
        return serve_initialize(request, payload, principal) if payload["method"] == "initialize"

        session = resolve_session(request, principal)
        return session unless session.is_a?(McpInboundSession)

        serve_in_session(request, payload, principal, session)
      rescue JSON::ParserError
        rpc_error(-32700, "Parse error")
      end

      def serve_initialize(request, payload, principal)
        started_at = Time.current
        result     = @toolset.deliver(payload, context: call_context(principal))

        session = McpInboundSession.create!(
          server_name:   server_name,
          mount_key:     mount_key,
          session_id:    result.session_id || SecureRandom.uuid,
          principal:     principal.label,
          principal_key: principal.key,
          last_used_at:  Time.current
        )
        record_event(session, request, payload, result, started_at, principal)

        respond(result, session_id: session.session_id)
      end

      def serve_in_session(request, payload, principal, session)
        started_at = Time.current
        session.touch(:last_used_at)

        # Notifications are acknowledged, logged, and not dispatched — the
        # toolset protocol surface is request/response only.
        unless payload.key?("id")
          record_event(session, request, payload, nil, started_at, principal)
          return accepted
        end

        result = @toolset.deliver(payload, session_id: session.session_id,
                                           context:    call_context(principal))
        record_event(session, request, payload, result, started_at, principal)

        respond(result)
      end

      def handle_delete(request, principal)
        session = resolve_session(request, principal)
        return session unless session.is_a?(McpInboundSession)

        started_at = Time.current
        session.update!(terminated_at: Time.current, last_used_at: Time.current)
        record_event(session, request, {}, nil, started_at, principal)

        no_content
      end

      # McpInboundSession, or a Rack error response: 400 without the header,
      # 404 for an unknown or terminated session (the client's signal to
      # re-initialize).
      #
      # Lookup is scoped to (mount_key, session_id, principal_key): a valid
      # principal B who obtains principal A's session_id cannot use or delete it
      # — B's principal_key does not match A's row, so the row is invisible and
      # B gets a 404 exactly as for any unknown session. The `principal` scope
      # ALSO closes the mismatch where B's key differs from the session owner's.
      def resolve_session(request, principal)
        header = request.headers["Mcp-Session-Id"]
        return bad_request if header.blank?

        McpInboundSession.active
          .where(mount_key: mount_key, session_id: header, principal_key: principal.key)
          .first || not_found
      end

      def call_context(principal)
        CallContext.new(agent: nil, loop: nil, principal: principal.to_context)
      end

      def server_name
        @toolset.class.server_name
      end

      # Stable identity for this mount: the explicit mount: option, else the
      # toolset's server_name (so a single mount keeps its historical namespace).
      def mount_key
        @mount || server_name
      end

      def record_event(session, request, payload, result, started_at, principal)
        SolidLoop::Event.create!(
          eventable:     session,
          name:          event_name(request, payload),
          http_method:   request.request_method,
          url:           request.path,
          principal_key: principal&.key,
          request_data:  payload,
          response_data: result ? result.raw_response || {} : {},
          duration:      Time.current - started_at,
          log:           wire_log(payload, result)
        )
      end

      def event_name(request, payload)
        return "mcp_inbound_terminate" if request.request_method == "DELETE"

        "mcp_inbound_#{payload['method'].to_s.tr('/', '_')}"
      end

      def wire_log(payload, result)
        lines = [ "request: #{JSON.pretty_generate(payload)}" ]
        if result
          lines << "status: #{result.status}"
          lines << "response: #{JSON.pretty_generate(result.raw_response || {})}"
        end
        lines.join("\n")
      end

      def valid_jsonrpc?(payload)
        payload.is_a?(Hash) && payload["jsonrpc"] == "2.0" && payload["method"].is_a?(String)
      end

      def bearer_token(request)
        scheme, token = request.authorization.to_s.split(" ", 2)
        token if scheme&.casecmp?("bearer")
      end

      def respond(result, session_id: nil)
        headers = { "content-type" => "application/json" }
        sid = session_id || result.session_id
        headers["mcp-session-id"] = sid if sid
        [result.status || 200, headers, [JSON.generate(result.body)]]
      end

      # Protocol errors ride HTTP 200 with a JSON-RPC error object; HTTP
      # status codes are reserved for transport-level outcomes.
      def rpc_error(code, message, id = nil)
        body = { "jsonrpc" => "2.0", "id" => id, "error" => { "code" => code, "message" => message } }
        [200, { "content-type" => "application/json" }, [JSON.generate(body)]]
      end

      def unauthorized
        [401, {}, []]
      end

      def bad_request
        [400, {}, []]
      end

      def not_found
        [404, {}, []]
      end

      def accepted
        [202, {}, []]
      end

      def no_content
        [204, {}, []]
      end

      def method_not_allowed
        [405, { "allow" => ALLOWED_METHODS.join(", ") }, []]
      end
    end
  end
end
