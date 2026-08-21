module SolidLoop
  # A plain entry point for `SolidLoop.prune!`, installed by the host with
  # whatever scheduler it already runs — the gem does NOT own a scheduler, for
  # the same reason ReaperJob does not.
  #
  # Unlike the reaper this is NOT a per-minute concern: retention is measured in
  # days, so daily is the natural cadence.
  #
  #   # good_job:
  #   config.good_job.cron = {
  #     solid_loop_reaper:  { cron: "* * * * *", class: "SolidLoop::ReaperJob" },
  #     solid_loop_janitor: { cron: "17 4 * * *", class: "SolidLoop::JanitorJob" }
  #   }
  #
  # A no-op unless at least one retention window is configured. Idempotent and
  # safe to run concurrently.
  class JanitorJob < ApplicationJob
    queue_as :solid_loop_maintenance

    def perform
      SolidLoop.prune!
    end
  end
end
