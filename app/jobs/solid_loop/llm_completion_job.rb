module SolidLoop
  class LlmCompletionJob < ApplicationJob
    queue_as :solid_loop_llm

    READ_TIMEOUT = 600 # 10 minutes
    EVENTS_SAVE_BEFORE_REQUEST = true # two phase event save, good for slow models debugging
    HTTP_STREAMING_UPDATE_MODEL_INTERVAL = 2 # seconds - update model content every N seconds

    def perform(loop_id)
      context = SolidLoop::Pipeline::Context.new(loop_id: loop_id)

      pipeline = SolidLoop::Pipeline.new(SolidLoop.llm_middlewares.middlewares)
      pipeline.call(context)
    end
  end
end
