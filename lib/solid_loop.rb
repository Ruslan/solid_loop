require "solid_loop/version"
require "solid_loop/engine"
require "solid_loop/mcp_client"

module SolidLoop
  class CancellationError < StandardError; end

  class << self
    def llm_middlewares
      @llm_middlewares ||= Pipeline::Builder.new([
        Middlewares::ErrorHandling,
        Middlewares::AgentInitialization,
        Middlewares::MessageBuilding,
        Middlewares::EventLogging,
        Middlewares::NetworkCalling,
        Middlewares::ResponseParsing
      ])
    end

    def tool_middlewares
      @tool_middlewares ||= Pipeline::Builder.new([
        ToolMiddlewares::ErrorHandling,
        ToolMiddlewares::AgentInitialization,
        ToolMiddlewares::EventLogging,
        ToolMiddlewares::ToolExecution,
        ToolMiddlewares::ResponseCreation
      ])
    end

    def configure
      yield self
    end
  end
end
