module SolidLoop
  class ApplicationController < ActionController::Base
    layout "solid_loop/admin"

    # `SolidLoop::ApplicationHelper` is picked up by Rails' name convention
    # (ApplicationController -> ApplicationHelper); anything else has to be
    # declared, because an isolated engine's `app/helpers` is not added to the
    # host application's helpers path.
    helper SolidLoop::MetricsHelper

    private

    def paginate(scope, per_page: 50)
      current_page = params.fetch(:page, 1).to_i
      current_page = 1 if current_page < 1

      total_count = scope.count
      total_pages = (total_count.to_f / per_page).ceil
      current_page = total_pages if total_pages.positive? && current_page > total_pages
      current_page = 1 if current_page < 1

      records = scope.limit(per_page).offset((current_page - 1) * per_page)

      {
        records: records,
        current_page: current_page,
        prev_page: current_page > 1 ? current_page - 1 : nil,
        next_page: current_page < total_pages ? current_page + 1 : nil,
        total_count: total_count,
        total_pages: total_pages,
        per_page: per_page
      }
    end
  end
end
