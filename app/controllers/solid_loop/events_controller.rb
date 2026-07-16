module SolidLoop
  class EventsController < ApplicationController
    def index
      @pagination = paginate(SolidLoop::Admin::EventsQuery.new(params).call)
      @events = @pagination[:records]
    end

    def show
      @event = SolidLoop::Event.find(params[:id])
    end
  end
end
