module SolidLoop
  module Mcp
    # Resolves an agent `mcps` entry into a transport and a protocol client.
    # Three entry forms (name: is required in all):
    #   { name:, url:, api_token:, ... }  — HTTP sugar   -> Mcp::HttpTransport
    #   { name:, toolset: SearchTools }   — in-process    -> the toolset itself
    #   { name:, transport: object }      — general form  -> any Mcp::Transport
    module ClientFactory
      module_function

      def client_for(mcp_config, context: nil)
        validate_session_recovery!(mcp_config)

        SolidLoop::McpClient.new(
          transport:         transport_for(mcp_config),
          context:           context,
          initialize_params: mcp_config[:initialize_params] || {},
          stateless:         mcp_config.fetch(:stateless, transport_kind(mcp_config) != "http")
        )
      end

      def transport_for(mcp_config)
        if (toolset = mcp_config[:toolset])
          toolset.is_a?(Class) ? toolset.new : toolset
        elsif mcp_config[:transport]
          mcp_config[:transport]
        elsif mcp_config[:url]
          HttpTransport.new(
            url:     mcp_config[:url],
            token:   mcp_config[:api_token] || ENV["MCP_API_TOKEN"],
            timeout: mcp_config[:timeout] || 60,
            headers: mcp_config[:custom_headers] || {}
          )
        else
          raise SolidLoop::McpError,
                "MCP config '#{mcp_config[:name]}' must provide url:, toolset:, or transport:"
        end
      end

      # Validated eagerly — a typo must surface at session init, not months
      # later when a session actually expires.
      def validate_session_recovery!(mcp_config)
        value = mcp_config.fetch(:session_recovery, :auto).to_sym
        return if %i[auto fail].include?(value)

        raise SolidLoop::McpError,
              "Invalid session_recovery #{value.inspect} for '#{mcp_config[:name]}' (use :auto or :fail)"
      end

      def transport_kind(mcp_config)
        return "local" if mcp_config[:toolset]

        if (transport = mcp_config[:transport])
          return transport.is_a?(StdioTransport) ? "stdio" : "custom"
        end

        "http"
      end
    end
  end
end
