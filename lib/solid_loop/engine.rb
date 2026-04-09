require_relative "pipeline/context"
require_relative "pipeline/tool_context"
require_relative "pipeline"
require_relative "llm_metrics"

module SolidLoop
  class Engine < ::Rails::Engine
    isolate_namespace SolidLoop
  end
end
