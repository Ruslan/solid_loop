module SolidLoop
  class MessagesController < ApplicationController
    # Same reasoning as EventsController::LIST_COLUMNS: the list renders a role,
    # a model name and token counts, while `content` / `reasoning_content` /
    # `tool_calls_raw` are the biggest columns on the table (a single reasoning
    # blob routinely runs to thousands of characters). Narrowed after pagination
    # so the count query is unaffected.
    LIST_COLUMNS = %i[
      id loop_id role metadata cost created_at
      tokens_total tokens_prompt tokens_completion tokens_prompt_cached
    ].freeze

    def index
      @pagination = paginate(SolidLoop::Admin::MessagesQuery.new(params).call)
      @messages = @pagination[:records].select(*LIST_COLUMNS)
    end

    def show
      @message = SolidLoop::Message.find(params[:id])
    end
  end
end
