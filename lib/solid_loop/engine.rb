require_relative "pipeline/context"
require_relative "pipeline/tool_context"
require_relative "pipeline"
require_relative "llm_metrics"

module SolidLoop
  class Engine < ::Rails::Engine
    isolate_namespace SolidLoop

    initializer "solid_loop.mime_types" do
      Mime::Type.register "text/vnd.turbo-stream.html", :turbo_stream unless Mime[:turbo_stream]
    end
  end
end
