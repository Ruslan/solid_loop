module SolidLoop
  class DashboardController < ApplicationController
    PERIODS = %w[hour day week].freeze

    # Operational order: what is happening now first, what is done last.
    LOOP_STATUS_ORDER = %w[running queued init paused completed failed].freeze

    def index
      @period = normalize_period(params[:period])
      @window_label = window_label(@period)
    end

    def stats
      period = normalize_period(params[:period])

      render json: {
        period: period,
        window_label: window_label(period),
        buckets: buckets(period),
        llm_calls: fill_buckets(llm_calls_by_period(period), period),
        tool_calls: fill_buckets(tool_calls_by_period(period), period),
        cost: fill_buckets(cost_by_period(period), period, default: 0.0),
        tokens: tokens_by_period(period),
        top_agents: top_agents_by_cost(period),
        failed: fill_buckets(failed_by_period(period), period),
        loop_statuses: loop_statuses(period),
        throughput: throughput(period),
        summary: summary_stats(period)
      }
    end

    private

    def normalize_period(value)
      PERIODS.include?(value) ? value : "hour"
    end

    def sql_period(period)
      case period
      when "day" then "date_trunc('day', created_at)"
      when "week" then "date_trunc('week', created_at)"
      else "date_trunc('hour', created_at)"
      end
    end

    # Start of the reporting window, aligned DOWN to a bucket boundary.
    #
    # A raw `24.hours.ago` opens the window mid-bucket, which costs twice: the
    # oldest column is a partial hour drawn next to whole ones, and the axis
    # needs 25 hourly buckets to cover 24 hours — two of which format to the
    # same label ("9 PM"). Chartkick keys its categorical series BY LABEL, so
    # the duplicate silently collapsed and the current hour's bar was drawn on
    # top of yesterday's, 24 columns to the left of where it belongs.
    #
    # Aligned, the window is exactly 24 / 30 / 12 whole buckets with unique
    # labels, and the KPI totals equal the sum of the bars beneath them.
    def interval(period)
      now = Time.current.utc

      case period
      when "day" then bucket_floor("day", now) - 29.days
      when "week" then bucket_floor("week", now) - 11.weeks
      else bucket_floor("hour", now) - 23.hours
      end
    end

    # Human name for the window `interval` opens, so every number on the page can
    # say what it is counting instead of leaving the reader to guess.
    def window_label(period)
      case period
      when "day" then "last 30 days"
      when "week" then "last 12 weeks"
      else "last 24 hours"
      end
    end

    # --- Shared time axis -------------------------------------------------
    #
    # Every series is grouped with `date_trunc`, which only emits buckets that
    # actually have rows. Charts drawn from those hashes therefore each get their
    # OWN x-axis: Tokens would show 5PM/7PM/8PM while LLM Calls showed 5–9PM, and
    # the two panels could not be compared by eye. We generate the full bucket
    # list for the selected window once and left-join every series onto it, so a
    # quiet hour renders as a visible zero and all panels share one axis.

    def bucket_step(period)
      case period
      when "day" then 1.day
      when "week" then 1.week
      else 1.hour
      end
    end

    def bucket_floor(period, time)
      case period
      when "day" then time.beginning_of_day
      # Postgres `date_trunc('week', ...)` is ISO: weeks start Monday. Pin the
      # Ruby side to Monday too rather than inheriting a host's
      # `Date.beginning_of_week`, or generated keys would miss the data keys.
      when "week" then time.beginning_of_week(:monday)
      else time.beginning_of_hour
      end
    end

    # Canonical string form of a bucket. Matches how Rails serializes the Time
    # keys `group(date_trunc(...))` returns, so generated and queried buckets
    # collide exactly ("2026-08-18T21:00:00.000Z") and the browser can parse it.
    def bucket_key(value)
      time = value.is_a?(String) ? Time.zone.parse(value) : value
      time.to_time.getutc.iso8601(3)
    end

    def buckets(period)
      @buckets ||= {}
      @buckets[period] ||= begin
        step = bucket_step(period)
        cursor = bucket_floor(period, interval(period).utc)
        last = bucket_floor(period, Time.current.utc)

        keys = []
        while cursor <= last
          keys << bucket_key(cursor)
          cursor += step
        end
        keys
      end
    end

    def fill_buckets(hash, period, default: 0)
      normalized = hash.each_with_object({}) do |(key, value), acc|
        acc[bucket_key(key)] = value
      end

      buckets(period).index_with { |key| normalized.fetch(key, default) }
    end

    # --- Series -----------------------------------------------------------

    def llm_calls_by_period(period)
      SolidLoop::Event.where(name: "llm_completion").where("created_at >= ?", interval(period))
                      .group(sql_period(period)).count
    end

    def tool_calls_by_period(period)
      SolidLoop::Event.where(name: "mcp_tool_call").where("created_at >= ?", interval(period))
                      .group(sql_period(period)).count
    end

    def cost_by_period(period)
      SolidLoop::Loop.where("created_at >= ?", interval(period))
                     .group(sql_period(period)).sum(:cost)
                     .transform_values(&:to_f)
    end

    def tokens_by_period(period)
      loops = SolidLoop::Loop.where("created_at >= ?", interval(period))
                             .group(sql_period(period))
                             .sum(:tokens_total)

      [ { name: "Tokens", data: fill_buckets(loops, period) } ]
    end

    def top_agents_by_cost(period)
      SolidLoop::Loop.where("created_at >= ?", interval(period))
                     .group(:agent_class_name)
                     .order(Arel.sql("sum_cost DESC"))
                     .limit(5)
                     .sum(:cost)
    end

    def failed_by_period(period)
      SolidLoop::Loop.where(status: "failed").where("created_at >= ?", interval(period))
                     .group(sql_period(period)).count
    end

    # Loop population by lifecycle state. Never surfaced anywhere in the admin
    # before, yet it is the first question an operator asks ("is anything stuck
    # running? is the queue draining?"). Always returns every status, including
    # the ones at zero, so the shape of the row does not jump around between
    # polls and an absent status reads as "none" rather than "not measured".
    def loop_statuses(period)
      counts = SolidLoop::Loop.where("created_at >= ?", interval(period)).group(:status).count
      LOOP_STATUS_ORDER.index_with { |status| counts[status].to_i }
    end

    # Generation throughput: tokens per second and time to first token, the two
    # numbers that actually differ when you swap a model or a GPU. Both are
    # recorded per message (`tps`, `ttft`) and were never shown anywhere.
    #
    # Only rows that actually measured something are averaged — a `system`,
    # `user` or `tool` message stores 0.0 for both, and folding those zeros into
    # the mean would report a throughput no model ever achieved. Each metric
    # carries its own sample count because they are not populated together:
    # `tps` is now written for every dialect (the provider's own rate when it
    # reports one, else derived at commit time — see Message.derive_tps), while
    # `ttft` is only measured on the streaming path.
    #
    # The `NULLIF(tps, 0)` filter stays load-bearing. A zero means "the decode
    # window was too short to measure", not "this turn achieved zero throughput",
    # and folding those into the mean would understate the panel. The explosive
    # case this once guarded against — a window collapsing toward zero and the
    # quotient reaching the thousands — is now excluded at write time by
    # Message::MIN_DECODE_WINDOW, so such a turn stores 0.0 and is skipped here.
    def throughput(period)
      scope = SolidLoop::Message.where("created_at >= ?", interval(period))

      avg_tps, tps_samples, avg_ttft, ttft_samples = scope.pick(
        Arel.sql("AVG(NULLIF(tps, 0))"),
        Arel.sql("COUNT(*) FILTER (WHERE tps > 0)"),
        Arel.sql("AVG(NULLIF(ttft, 0))"),
        Arel.sql("COUNT(*) FILTER (WHERE ttft > 0)")
      )

      {
        tps: avg_tps && avg_tps.to_f.round(2),
        tps_samples: tps_samples.to_i,
        ttft: avg_ttft && avg_ttft.to_f.round(3),
        ttft_samples: ttft_samples.to_i
      }
    end

    def summary_stats(period)
      failed_counts = failed_split(period)

      {
        llm_calls: SolidLoop::Event.where(name: "llm_completion").where("created_at >= ?", interval(period)).count,
        tool_calls: SolidLoop::Event.where(name: "mcp_tool_call").where("created_at >= ?", interval(period)).count,
        cost: SolidLoop::Loop.where("created_at >= ?", interval(period)).sum(:cost).to_f.round(3),
        failed: failed_counts[:agent] + failed_counts[:infra],
        failed_agent: failed_counts[:agent],
        failed_infra: failed_counts[:infra]
      }
    end

    # Split failed loops into genuine agent-logic failures vs. infra/provider
    # (transport, HTTP error envelope, PII-redaction) failures by classifying
    # the captured terminal error message. Read-only, no schema change.
    def failed_split(period)
      messages = SolidLoop::Loop
                 .where(status: "failed")
                 .where("created_at >= ?", interval(period))
                 .pluck(:error_message)

      messages.each_with_object(agent: 0, infra: 0) do |msg, acc|
        acc[SolidLoop::ApplicationHelper.classify_failure(msg)] += 1
      end
    end
  end
end
