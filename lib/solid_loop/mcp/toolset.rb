module SolidLoop
  module Mcp
    # In-process MCP server: a toolset IS both the server and its transport.
    # `deliver` dispatches initialize / tools/list / tools/call without HTTP,
    # preserving the JSON boundary (string keys) so local and remote behavior
    # cannot drift. See docs/guides/mcp_transports.md.
    #
    #   class SearchTools < SolidLoop::Mcp::Toolset
    #     server_name "search"
    #
    #     tool "fetch_url",
    #          description: "Fetch a URL and return a text summary",
    #          input_schema: { type: "object", properties: {} } do |args, ctx|
    #       Search::Fetch.call(loop: ctx.loop).to_json
    #     end
    #   end
    class Toolset
      include Transport

      # Raised inside a tool handler to return an intentional, user-facing
      # message to the caller (passed through verbatim in the isError result).
      # Any OTHER StandardError is treated as an internal fault: it is logged
      # server-side and the caller gets an opaque message, so SQL/paths/tenant
      # detail never leak across the public boundary. See handle_tools_call.
      class PublicToolError < StandardError; end

      # Opaque text returned for an unexpected internal exception.
      OPAQUE_TOOL_ERROR = "Internal error executing tool".freeze

      ToolDefinition   = Struct.new(:name, :description, :input_schema, :handler, keyword_init: true)
      PromptDefinition = Struct.new(:name, :description, :arguments, :handler, keyword_init: true)

      # A focused, dependency-free validator for the subset of JSON Schema the
      # DSL actually uses: object `required` and top-level `properties` types
      # (plus `additionalProperties: false` to reject unknown fields). It is not
      # a full JSON-Schema implementation — the aim is to keep obviously wrong
      # calls out of handlers, not to validate deep structures.
      module SchemaValidator
        # JSON Schema type name => a predicate on the (string-keyed, JSON-parsed)
        # argument value.
        TYPE_CHECKS = {
          "string"  => ->(v) { v.is_a?(String) },
          "integer" => ->(v) { v.is_a?(Integer) },
          "number"  => ->(v) { v.is_a?(Numeric) && !v.is_a?(TrueClass) && !v.is_a?(FalseClass) },
          "boolean" => ->(v) { v == true || v == false },
          "array"   => ->(v) { v.is_a?(Array) },
          "object"  => ->(v) { v.is_a?(Hash) },
          "null"    => ->(v) { v.nil? }
        }.freeze

        # Returns a human-readable violation string, or nil when arguments
        # satisfy the schema. A non-object schema (or a schema whose type is not
        # "object") is treated as "no constraints" — validation is best-effort.
        def self.violation(input_schema, arguments)
          schema = normalize(input_schema)
          return nil unless schema.is_a?(Hash)

          type = schema["type"]
          return nil if type && type != "object"
          return "arguments must be an object" unless arguments.is_a?(Hash)

          required_violation(schema, arguments) ||
            additional_violation(schema, arguments) ||
            property_type_violation(schema, arguments)
        end

        def self.required_violation(schema, arguments)
          missing = Array(schema["required"]).reject { |name| arguments.key?(name.to_s) }
          "missing required argument(s): #{missing.join(', ')}" if missing.any?
        end

        def self.additional_violation(schema, arguments)
          return nil unless schema["additionalProperties"] == false

          allowed = (schema["properties"] || {}).keys
          extra   = arguments.keys - allowed
          "unexpected argument(s): #{extra.join(', ')}" if extra.any?
        end

        def self.property_type_violation(schema, arguments)
          properties = schema["properties"]
          return nil unless properties.is_a?(Hash)

          properties.each do |name, spec|
            next unless arguments.key?(name)

            expected = spec.is_a?(Hash) ? spec["type"] : nil
            next unless expected

            checks = Array(expected).map { |t| TYPE_CHECKS[t] }
            # If any declared type is unknown to us, don't enforce this property
            # (best-effort — we can't judge what we don't understand).
            next if checks.any?(&:nil?)

            ok = checks.any? { |check| check.call(arguments[name]) }
            return "argument '#{name}' must be #{Array(expected).join(' or ')}" unless ok
          end
          nil
        end

        # Schemas are declared with symbol keys in the DSL but arrive JSON-parsed
        # (string keys) over the wire; normalize to string keys so both match.
        def self.normalize(value)
          return value unless value.is_a?(Hash) || value.is_a?(Array)

          JSON.parse(JSON.generate(value))
        end
      end

      class << self
        def server_name(value = nil)
          @server_name = value.to_s if value

          klass = self
          while klass.respond_to?(:own_tools)
            explicit = klass.instance_variable_get(:@server_name)
            return explicit if explicit
            klass = klass.superclass
          end

          name.to_s.demodulize.underscore
        end

        # The version reported in `initialize` -> serverInfo.version. Defaults to
        # the GEM's version, which is almost never what a host means: semantically
        # this is the version of YOUR MCP server, and leaking the transport's
        # version tells clients nothing while exposing an internal detail.
        #
        #   class SearchTools < SolidLoop::Mcp::Toolset
        #     server_name    "search"
        #     server_version "1.0.0"
        #   end
        def server_version(value = nil)
          @server_version = value.to_s if value

          klass = self
          while klass.respond_to?(:own_tools)
            explicit = klass.instance_variable_get(:@server_version)
            return explicit if explicit
            klass = klass.superclass
          end

          SolidLoop::VERSION
        end

        def tool(tool_name, description:, input_schema:, &block)
          raise ArgumentError, "tool '#{tool_name}' requires a block" unless block

          own_tools[tool_name.to_s] = ToolDefinition.new(
            name:         tool_name.to_s,
            description:  description,
            input_schema: input_schema,
            handler:      block
          )
        end

        # A reusable, parameterized message template served via prompts/get.
        # The block returns a String (wrapped into a single user message) or a
        # ready-made messages array.
        #
        #   prompt "audit_report",
        #          description: "Skeleton for a period audit",
        #          arguments: [ { name: "period", description: "e.g. 2026-Q1", required: true } ] do |args, ctx|
        #     "Audit the #{args['period']} period and list anomalies."
        #   end
        def prompt(prompt_name, description:, arguments: [], &block)
          raise ArgumentError, "prompt '#{prompt_name}' requires a block" unless block

          own_prompts[prompt_name.to_s] = PromptDefinition.new(
            name:        prompt_name.to_s,
            description: description,
            arguments:   arguments,
            handler:     block
          )
        end

        # Declared tools, including those inherited from parent toolsets.
        def tools
          parent = superclass.respond_to?(:tools) ? superclass.tools : {}
          parent.merge(own_tools)
        end

        def own_tools
          @own_tools ||= {}
        end

        def prompts
          parent = superclass.respond_to?(:prompts) ? superclass.prompts : {}
          parent.merge(own_prompts)
        end

        def own_prompts
          @own_prompts ||= {}
        end
      end

      def deliver(payload, session_id: nil, context: nil)
        request = json_boundary(payload)

        body =
          case request["method"]
          when "initialize"   then handle_initialize(request, context) { |sid| session_id = sid }
          # Base-protocol liveness check: either party may send it at any time and
          # the responder MUST reply promptly with an empty result. Answering
          # "method not found" makes well-behaved clients treat the server as dead.
          when "ping"         then success_envelope(request, {})
          when "tools/list"   then success_envelope(request, "tools" => tool_specs)
          when "tools/call"   then handle_tools_call(request, context)
          when "prompts/list" then success_envelope(request, "prompts" => prompt_specs)
          when "prompts/get"  then handle_prompts_get(request, context)
          else error_envelope(request, -32601, "Method not found: #{request['method']}")
          end

        Result.new(
          body:         body,
          session_id:   session_id,
          raw_request:  payload,
          raw_response: body,
          status:       200
        )
      end

      # Toolsets are stateless by default (nil => SolidLoop synthesizes a
      # session id). Override to mint a real session id and receive it back
      # on subsequent calls.
      def on_initialize(_params, _context)
        nil
      end

      # --- Dynamic catalogs -----------------------------------------------------
      #
      # The `tool` / `prompt` DSL registers at class-load time, which is wrong for
      # a host whose catalog lives in the database and changes without a deploy.
      # These four instance methods are the seam: they default to the static DSL,
      # and overriding them serves the catalog from anywhere. They are consulted
      # on EVERY request (list, get, call) and by `capabilities`, so a prompt row
      # added a second ago is advertised on the next `prompts/list`.
      #
      # Build entries with the same Structs the DSL uses:
      #
      #   def available_prompts
      #     SavedPrompt.active.each_with_object({}) do |row, acc|
      #       acc[row.name] = PromptDefinition.new(
      #         name: row.name, description: row.description, arguments: row.arguments,
      #         handler: ->(args, _ctx) { format(row.body, args) }
      #       )
      #     end
      #   end
      #
      # Must be TOTAL: `capabilities` calls `available_prompts` during
      # `initialize`, so a raising override fails the handshake, not one request.
      # Keys are String names; return {} for "none".
      def available_tools
        self.class.tools
      end

      def find_tool(name)
        available_tools[name.to_s]
      end

      def available_prompts
        self.class.prompts
      end

      def find_prompt(name)
        available_prompts[name.to_s]
      end

      # --- Public extension contract -------------------------------------------
      #
      # `deliver` is the documented override point ("the toolset IS the
      # transport"), so the envelope builders an override needs to answer a
      # request are PUBLIC API and covered by the gem's compatibility promise.
      # They were private, which forced every override to reach through `send` or
      # to depend on private methods that a patch release could rename.
      #
      #   def deliver(payload, session_id: nil, context: nil)
      #     request = json_boundary(payload)
      #     return super unless request["method"] == "resources/list"
      #
      #     Result.new(body: success_envelope(request, "resources" => []),
      #                session_id: session_id, raw_request: payload,
      #                raw_response: nil, status: 200)
      #   end

      def success_envelope(request, result)
        { "jsonrpc" => "2.0", "id" => request["id"], "result" => result }
      end

      def error_envelope(request, code, message)
        { "jsonrpc" => "2.0", "id" => request["id"], "error" => { "code" => code, "message" => message } }
      end

      # Round-trips through JSON so symbol keys, Time, BigDecimal and friends
      # arrive at the client exactly as a remote transport would deliver them —
      # in-process and HTTP behavior cannot drift.
      def json_boundary(value)
        JSON.parse(JSON.generate(value))
      end

      # Wraps a handler's return value in MCP result shape: a Hash becomes both
      # `structuredContent` and its serialized text twin, anything else becomes a
      # single text block.
      def tool_result(value)
        case value
        when Hash
          structured = json_boundary(value)
          {
            "content"           => [ { "type" => "text", "text" => JSON.generate(structured) } ],
            "structuredContent" => structured
          }
        else
          { "content" => [ { "type" => "text", "text" => value.to_s } ] }
        end
      end

      private

      def handle_initialize(request, context)
        yield on_initialize(request["params"] || {}, context)

        success_envelope(request,
          "protocolVersion" => "2024-11-05",
          "capabilities"    => capabilities,
          "serverInfo"      => { "name" => self.class.server_name, "version" => self.class.server_version })
      end

      # prompts is advertised only when prompts are actually declared.
      def capabilities
        caps = { "tools" => {} }
        caps["prompts"] = {} if available_prompts.any?
        caps
      end

      def handle_tools_call(request, context)
        params     = request["params"] || {}
        definition = find_tool(params["name"])
        return error_envelope(request, -32602, "Unknown tool: #{params['name']}") unless definition

        arguments = params["arguments"] || {}

        # Enforce the advertised inputSchema before dispatch: missing/wrong-typed
        # arguments are a caller error (-32602), not something the handler should
        # ever see. Returned as a protocol error, distinct from an isError result.
        violation = SchemaValidator.violation(definition.input_schema, arguments)
        return error_envelope(request, -32602, "Invalid params: #{violation}") if violation

        # Surface the wire-level idempotency key uniformly: handlers reached
        # through Mcp::Server (external client) get it from `_meta` just like
        # in-process handlers get it from McpToolExecutionService.
        if context && context.idempotency_key.nil?
          context.idempotency_key = params.dig("_meta", "solidloop/idempotencyKey")
        end

        value = definition.handler.call(arguments, context)
        success_envelope(request, tool_result(value))
      rescue PublicToolError => e
        # Intentional, user-facing message — passed through verbatim.
        success_envelope(request,
          "content" => [ { "type" => "text", "text" => e.message } ],
          "isError" => true)
      rescue StandardError => e
        # Unexpected internal fault: log the detail, return an opaque message so
        # SQL/paths/tenant/credential detail never leak to the public boundary.
        log_tool_error(definition.name, e)
        success_envelope(request,
          "content" => [ { "type" => "text", "text" => OPAQUE_TOOL_ERROR } ],
          "isError" => true)
      end

      def log_tool_error(tool_name, error)
        return unless defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger

        Rails.logger.error(
          "SolidLoop::Mcp::Toolset tool '#{tool_name}' raised " \
          "#{error.class}: #{error.message}\n#{Array(error.backtrace).take(10).join("\n")}"
        )
      end

      # Unlike tools/call there is no isError shape for prompts, so handler
      # exceptions become a -32603 protocol error instead of propagating.
      def handle_prompts_get(request, context)
        params     = request["params"] || {}
        definition = find_prompt(params["name"])
        return error_envelope(request, -32602, "Unknown prompt: #{params['name']}") unless definition

        arguments = params["arguments"] || {}
        required  = json_boundary(definition.arguments).select { |a| a["required"] }.map { |a| a["name"] }
        missing   = required.reject { |name| arguments.key?(name) }
        if missing.any?
          return error_envelope(request, -32602, "Missing required prompt arguments: #{missing.join(', ')}")
        end

        value = definition.handler.call(arguments, context)
        success_envelope(request,
          "description" => definition.description,
          "messages"    => prompt_messages(value))
      rescue PublicToolError => e
        # Intentional, user-facing message — passed through verbatim.
        error_envelope(request, -32603, e.message)
      rescue StandardError => e
        # Prompts have no isError shape, so an internal fault becomes a -32603
        # protocol error — but with an OPAQUE message (same leak boundary as
        # tools/call), logging the detail server-side.
        log_tool_error("prompt:#{params['name']}", e)
        error_envelope(request, -32603, OPAQUE_TOOL_ERROR)
      end

      def prompt_messages(value)
        case value
        when Array then json_boundary(value)
        else [ { "role" => "user", "content" => { "type" => "text", "text" => value.to_s } } ]
        end
      end

      def prompt_specs
        available_prompts.values.map do |p|
          spec = { "name" => p.name, "description" => p.description }
          spec["arguments"] = json_boundary(p.arguments) if p.arguments.any?
          spec
        end
      end

      def tool_specs
        available_tools.values.map do |t|
          {
            "name"        => t.name,
            "description" => t.description,
            "inputSchema" => json_boundary(t.input_schema)
          }
        end
      end
    end
  end
end
