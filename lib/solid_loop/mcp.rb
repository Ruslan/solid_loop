require "solid_loop/mcp/transport"
require "solid_loop/mcp/result"
require "solid_loop/mcp/call_context"
require "solid_loop/mcp/principal"
require "solid_loop/mcp/http_transport"
require "solid_loop/mcp/stdio_transport"
require "solid_loop/mcp/toolset"
require "solid_loop/mcp/client_factory"
require "solid_loop/mcp/server"

module SolidLoop
  # MCP transport port and built-in adapters. See docs/guides/mcp_transports.md.
  module Mcp
    # Builds a mountable Rack endpoint serving one toolset to external MCP
    # clients. See Mcp::Server and docs/decisions/mcp-server.md.
    #
    # mount: a stable identity for THIS mount point. `server_name` comes from
    # the toolset class, so two mounts of the same class would share one session
    # namespace; pass a distinct `mount:` to keep them isolated. Defaults to the
    # toolset's server_name.
    def self.server(toolset, auth:, mount: nil)
      Server.new(toolset, auth: auth, mount: mount)
    end
  end
end
