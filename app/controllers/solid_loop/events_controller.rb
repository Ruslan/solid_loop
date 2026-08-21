module SolidLoop
  class EventsController < ApplicationController
    # The list only needs enough of an event to say what it was, how long it
    # took and whether it worked. `log` and `request_data` are the two fattest
    # columns on the table (tens of KB per row for a streamed completion), so a
    # 50-row page was hauling megabytes of payload to render a badge. Narrowed
    # AFTER pagination: the paginator still counts on the unrestricted relation,
    # where a multi-column select would turn `count` into COUNT(a, b, ...).
    LIST_COLUMNS = %i[id name loop_id duration response_data created_at].freeze

    def index
      @pagination = paginate(SolidLoop::Admin::EventsQuery.new(params).call)
      @events = @pagination[:records].select(*LIST_COLUMNS)
    end

    def show
      @event = SolidLoop::Event.find(params[:id])
    end
  end
end
