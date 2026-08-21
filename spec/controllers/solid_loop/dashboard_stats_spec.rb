require "rails_helper"

# Exercises the private stats-computation logic of DashboardController directly.
RSpec.describe SolidLoop::DashboardController, type: :controller do
  describe "#sql_period" do
    it "maps known periods to date_trunc expressions" do
      expect(controller.send(:sql_period, "day")).to include("day")
      expect(controller.send(:sql_period, "week")).to include("week")
      expect(controller.send(:sql_period, "hour")).to include("hour")
    end

    it "falls back to hour for unknown periods" do
      expect(controller.send(:sql_period, "bogus")).to include("hour")
    end
  end

  describe "#interval" do
    it "returns a period-appropriate cutoff aligned down to a bucket boundary" do
      now = Time.current.utc

      expect(controller.send(:interval, "hour")).to eq(now.beginning_of_hour - 23.hours)
      expect(controller.send(:interval, "day")).to eq(now.beginning_of_day - 29.days)
      expect(controller.send(:interval, "week")).to eq(now.beginning_of_week(:monday) - 11.weeks)
    end

    it "keeps the cutoff inside the window the label advertises" do
      expect(controller.send(:interval, "hour")).to be_between(24.hours.ago, 23.hours.ago)
      expect(controller.send(:interval, "day")).to be_between(30.days.ago, 29.days.ago)
      expect(controller.send(:interval, "week")).to be_between(12.weeks.ago, 11.weeks.ago)
    end
  end

  describe "#normalize_period" do
    it "accepts the three supported periods" do
      %w[hour day week].each do |period|
        expect(controller.send(:normalize_period, period)).to eq(period)
      end
    end

    it "falls back to hour for anything else" do
      [ nil, "", "bogus", "month" ].each do |value|
        expect(controller.send(:normalize_period, value)).to eq("hour")
      end
    end
  end

  describe "#buckets" do
    it "covers the window with one whole bucket per step" do
      expect(controller.send(:buckets, "hour").size).to eq(24)
      expect(controller.send(:buckets, "day").size).to eq(30)
      expect(controller.send(:buckets, "week").size).to eq(12)
    end

    it "starts at the interval cutoff and runs to the current bucket" do
      keys = controller.send(:buckets, "hour")

      expect(Time.zone.parse(keys.first)).to eq(controller.send(:interval, "hour"))
      expect(Time.zone.parse(keys.last)).to eq(Time.current.utc.beginning_of_hour)
    end

    it "emits strictly ascending, unique keys" do
      keys = controller.send(:buckets, "hour")

      expect(keys.uniq).to eq(keys)
      expect(keys.sort).to eq(keys)
    end
  end

  describe "#fill_buckets" do
    it "zero-fills every bucket the grouped query did not produce" do
      create(:solid_loop_event, name: "llm_completion", created_at: 1.hour.ago)

      filled = controller.send(:fill_buckets, controller.send(:llm_calls_by_period, "hour"), "hour")

      expect(filled.keys).to eq(controller.send(:buckets, "hour"))
      expect(filled.values.count(0)).to eq(23)
      expect(filled.values.sum).to eq(1)
    end

    it "gives every series the identical x-axis" do
      create(:solid_loop_event, name: "llm_completion", created_at: 1.hour.ago)
      create(:solid_loop_loop, tokens_total: 100, created_at: 3.hours.ago)

      llm = controller.send(:fill_buckets, controller.send(:llm_calls_by_period, "hour"), "hour")
      tokens = controller.send(:tokens_by_period, "hour").first[:data]

      expect(tokens.keys).to eq(llm.keys)
    end

    it "honours the default for series that carry a non-integer zero" do
      filled = controller.send(:fill_buckets, {}, "hour", default: 0.0)

      expect(filled.values.uniq).to eq([ 0.0 ])
    end
  end

  describe "#loop_statuses" do
    it "counts loops by status within the interval" do
      create(:solid_loop_loop, status: "running", created_at: 1.hour.ago)
      create(:solid_loop_loop, status: "running", created_at: 2.hours.ago)
      create(:solid_loop_loop, status: "completed", created_at: 1.hour.ago)

      statuses = controller.send(:loop_statuses, "hour")

      expect(statuses["running"]).to eq(2)
      expect(statuses["completed"]).to eq(1)
    end

    it "always reports every status, zeros included, in a stable order" do
      statuses = controller.send(:loop_statuses, "hour")

      expect(statuses.keys).to eq(SolidLoop::DashboardController::LOOP_STATUS_ORDER)
      expect(statuses.values).to all(eq(0))
    end

    it "excludes loops outside the interval" do
      create(:solid_loop_loop, status: "running", created_at: 40.days.ago)

      expect(controller.send(:loop_statuses, "hour")["running"]).to eq(0)
    end
  end

  describe "#throughput" do
    it "averages only the messages that actually measured something" do
      loop_record = create(:solid_loop_loop)
      create(:solid_loop_message, loop: loop_record, tps: 10.0, ttft: 1.0, created_at: 1.hour.ago)
      create(:solid_loop_message, loop: loop_record, tps: 20.0, ttft: 3.0, created_at: 1.hour.ago)
      # A user/tool row: stores 0.0 for both and must not drag the mean down.
      create(:solid_loop_message, loop: loop_record, tps: 0.0, ttft: 0.0, created_at: 1.hour.ago)

      result = controller.send(:throughput, "hour")

      expect(result[:tps]).to eq(15.0)
      expect(result[:tps_samples]).to eq(2)
      expect(result[:ttft]).to eq(2.0)
      expect(result[:ttft_samples]).to eq(2)
    end

    it "counts tps and ttft samples independently" do
      loop_record = create(:solid_loop_loop)
      create(:solid_loop_message, loop: loop_record, tps: 12.0, ttft: 0.0, created_at: 1.hour.ago)
      create(:solid_loop_message, loop: loop_record, tps: 0.0, ttft: 4.0, created_at: 1.hour.ago)

      result = controller.send(:throughput, "hour")

      expect(result[:tps]).to eq(12.0)
      expect(result[:tps_samples]).to eq(1)
      expect(result[:ttft]).to eq(4.0)
      expect(result[:ttft_samples]).to eq(1)
    end

    it "reports nil rather than a fabricated zero when nothing was measured" do
      result = controller.send(:throughput, "hour")

      expect(result[:tps]).to be_nil
      expect(result[:ttft]).to be_nil
      expect(result[:tps_samples]).to eq(0)
      expect(result[:ttft_samples]).to eq(0)
    end

    it "ignores messages outside the interval" do
      loop_record = create(:solid_loop_loop)
      create(:solid_loop_message, loop: loop_record, tps: 99.0, ttft: 9.0, created_at: 40.days.ago)

      expect(controller.send(:throughput, "hour")[:tps]).to be_nil
    end
  end

  describe "#summary_stats" do
    it "aggregates counts, cost and failures within the interval" do
      create(:solid_loop_event, name: "llm_completion", created_at: 1.hour.ago)
      create(:solid_loop_event, name: "mcp_tool_call", created_at: 1.hour.ago)
      create(:solid_loop_loop, cost: 1.5, created_at: 1.hour.ago)
      create(:solid_loop_loop, status: "failed", cost: 0.5, created_at: 1.hour.ago)

      stats = controller.send(:summary_stats, "hour")

      expect(stats[:llm_calls]).to eq(1)
      expect(stats[:tool_calls]).to eq(1)
      expect(stats[:cost]).to eq(2.0)
      expect(stats[:failed]).to eq(1)
    end

    it "excludes records outside the interval" do
      create(:solid_loop_event, name: "llm_completion", created_at: 2.days.ago)
      create(:solid_loop_loop, cost: 9.0, created_at: 2.days.ago)

      stats = controller.send(:summary_stats, "hour")

      expect(stats[:llm_calls]).to eq(0)
      expect(stats[:cost]).to eq(0.0)
    end
  end

  describe "#failed_split" do
    it "separates agent-logic failures from infra/provider failures" do
      create(:solid_loop_loop, status: "failed", error_message: "HTTP 403: PII detected",
             created_at: 1.hour.ago)
      create(:solid_loop_loop, status: "failed", error_message: "Faraday::ConnectionFailed",
             created_at: 1.hour.ago)
      create(:solid_loop_loop, status: "failed", error_message: "ToolError: bad input",
             created_at: 1.hour.ago)
      create(:solid_loop_loop, status: "failed", error_message: nil, created_at: 1.hour.ago)

      split = controller.send(:failed_split, "hour")

      expect(split[:infra]).to eq(2)
      expect(split[:agent]).to eq(2)
    end
  end

  describe "#summary_stats failed split" do
    it "exposes total, agent and infra failure counts" do
      create(:solid_loop_loop, status: "failed", error_message: "HTTP 500: boom",
             created_at: 1.hour.ago)
      create(:solid_loop_loop, status: "failed", error_message: "AgentBug: oops",
             created_at: 1.hour.ago)

      stats = controller.send(:summary_stats, "hour")

      expect(stats[:failed]).to eq(2)
      expect(stats[:failed_infra]).to eq(1)
      expect(stats[:failed_agent]).to eq(1)
    end
  end

  describe "#llm_calls_by_period" do
    it "counts llm_completion events grouped by period" do
      create(:solid_loop_event, name: "llm_completion", created_at: 1.hour.ago)
      create(:solid_loop_event, name: "mcp_tool_call", created_at: 1.hour.ago)

      expect(controller.send(:llm_calls_by_period, "hour").values.sum).to eq(1)
    end
  end

  describe "#tokens_by_period" do
    it "wraps grouped token totals in a named series" do
      create(:solid_loop_loop, tokens_total: 100, created_at: 1.hour.ago)

      series = controller.send(:tokens_by_period, "hour")

      expect(series.first[:name]).to eq("Tokens")
      expect(series.first[:data].values.sum).to eq(100)
    end
  end

  describe "#top_agents_by_cost" do
    it "sums cost grouped by agent class" do
      create(:solid_loop_loop, agent_class_name: "AgentA", cost: 3.0, created_at: 1.hour.ago)
      create(:solid_loop_loop, agent_class_name: "AgentA", cost: 2.0, created_at: 1.hour.ago)
      create(:solid_loop_loop, agent_class_name: "AgentB", cost: 1.0, created_at: 1.hour.ago)

      result = controller.send(:top_agents_by_cost, "hour")

      expect(result["AgentA"]).to eq(5.0)
      expect(result["AgentB"]).to eq(1.0)
    end
  end
end
