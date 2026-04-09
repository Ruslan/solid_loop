module SolidLoop
  class ToolExecutionJob < ApplicationJob
    queue_as :solid_loop_tool

    def perform(tool_call_id)
      # Pre-fetch basic objects to determine the agent class
      tool_call = SolidLoop::ToolCall.find(tool_call_id)
      message = tool_call.message
      loop_model = message.loop
      agent_class = loop_model.agent.class

      context = SolidLoop::Pipeline::ToolContext.new(tool_call_id: tool_call_id)
      context.tool_call = tool_call
      context.message = message
      context.loop = loop_model

      builder = SolidLoop::Pipeline::Builder.new(SolidLoop.tool_middlewares.middlewares)

      # Allow the host application agent to inject custom middlewares
      if agent_class.respond_to?(:configure_tool_middlewares)
        agent_class.configure_tool_middlewares(builder)
      end

      pipeline = SolidLoop::Pipeline.new(builder.middlewares)
      pipeline.call(context)
    end
  end
end
