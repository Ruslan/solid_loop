module SolidLoop
  class MessagesController < ApplicationController
    def index
      @pagination = paginate(SolidLoop::Admin::MessagesQuery.new(params).call)
      @messages = @pagination[:records]
    end

    def show
      @message = SolidLoop::Message.find(params[:id])
    end
  end
end
