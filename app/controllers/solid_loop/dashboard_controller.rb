module SolidLoop
  class DashboardController < ApplicationController
    def index
      @period = params[:period] || "hour"
    end

    def stats
      period = params[:period] || "hour"

      render json: {
        period: period,
        llm_calls: llm_calls_by_period(period),
        tool_calls: tool_calls_by_period(period),
        cost: cost_by_period(period),
        tokens: tokens_by_period(period),
        top_agents: top_agents_by_cost(period),
        failed: failed_by_period(period),
        summary: summary_stats(period)
      }
    end

    private

    def sql_period(period)
      case period
      when "day" then "date_trunc('day', created_at)"
      when "week" then "date_trunc('week', created_at)"
      else "date_trunc('hour', created_at)"
      end
    end

    def interval(period)
      case period
      when "day" then 30.days.ago
      when "week" then 12.weeks.ago
      else 24.hours.ago
      end
    end

    def llm_calls_by_period(period)
      SolidLoop::Event.where(name: "llm_completion").where("created_at > ?", interval(period))
                      .group(sql_period(period)).count
    end

    def tool_calls_by_period(period)
      SolidLoop::Event.where(name: "mcp_tool_call").where("created_at > ?", interval(period))
                      .group(sql_period(period)).count
    end

    def cost_by_period(period)
      SolidLoop::Loop.where("created_at > ?", interval(period))
                     .group(sql_period(period)).sum(:cost)
    end

    def tokens_by_period(period)
      # Simulating stacked token counts
      loops = SolidLoop::Loop.where("created_at > ?", interval(period))
                             .group(sql_period(period))
                             .sum(:tokens_total)
      # Not fully stacked without separate prompt/completion, but good enough for now
      [{ name: "Tokens", data: loops }]
    end

    def top_agents_by_cost(period)
      SolidLoop::Loop.where("created_at > ?", interval(period))
                     .group(:agent_class_name)
                     .order(Arel.sql("sum_cost DESC"))
                     .limit(5)
                     .sum(:cost)
    end

    def failed_by_period(period)
      SolidLoop::Loop.where(status: "failed").where("created_at > ?", interval(period))
                     .group(sql_period(period)).count
    end

    def summary_stats(period)
      failed_counts = failed_split(period)

      {
        llm_calls: SolidLoop::Event.where(name: "llm_completion").where("created_at > ?", interval(period)).count,
        tool_calls: SolidLoop::Event.where(name: "mcp_tool_call").where("created_at > ?", interval(period)).count,
        cost: SolidLoop::Loop.where("created_at > ?", interval(period)).sum(:cost).to_f.round(3),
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
                 .where("created_at > ?", interval(period))
                 .pluck(:error_message)

      messages.each_with_object(agent: 0, infra: 0) do |msg, acc|
        acc[SolidLoop::ApplicationHelper.classify_failure(msg)] += 1
      end
    end
  end
end
