require_relative "pipeline/context"
require_relative "pipeline/tool_context"
require_relative "pipeline"
require_relative "llm_metrics"

module SolidLoop
  class Engine < ::Rails::Engine
    isolate_namespace SolidLoop

    # Runs before the host's own `to_prepare` blocks (engine callbacks are
    # registered first), so a host that customizes the stack in `to_prepare`
    # re-applies its changes onto a freshly rebuilt stack rather than onto a
    # stale one — and never accumulates duplicates across reloads.
    config.to_prepare do
      SolidLoop.reset_middlewares!
    end

    initializer "solid_loop.mime_types" do
      Mime::Type.register "text/vnd.turbo-stream.html", :turbo_stream unless Mime[:turbo_stream]
    end
  end
end
