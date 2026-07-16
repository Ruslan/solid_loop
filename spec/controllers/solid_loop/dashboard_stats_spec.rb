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
    it "returns a period-appropriate cutoff time" do
      expect(controller.send(:interval, "day")).to be_within(1.minute).of(30.days.ago)
      expect(controller.send(:interval, "week")).to be_within(1.minute).of(12.weeks.ago)
      expect(controller.send(:interval, "hour")).to be_within(1.minute).of(24.hours.ago)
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
