require "rails_helper"

RSpec.describe "SolidLoop admin dashboard stats", type: :request do
  def get_stats(period = nil)
    path = "/solid_loop/dashboard/stats"
    path += "?period=#{period}" if period
    get path
    expect(response).to have_http_status(:ok)
    JSON.parse(response.body)
  end

  it "returns the full stats payload with all expected keys" do
    payload = get_stats
    %w[period llm_calls tool_calls cost tokens top_agents failed summary].each do |key|
      expect(payload).to have_key(key)
    end
    expect(payload["period"]).to eq("hour")
  end

  it "defaults to the hour period and returns empty series for empty data" do
    payload = get_stats
    expect(payload["llm_calls"]).to eq({})
    expect(payload["summary"]).to eq(
      "llm_calls" => 0, "tool_calls" => 0, "cost" => 0.0,
      "failed" => 0, "failed_agent" => 0, "failed_infra" => 0
    )
    expect(payload["tokens"].first["name"]).to eq("Tokens")
  end

  %w[hour day week].each do |period|
    it "responds for the #{period} period" do
      payload = get_stats(period)
      expect(payload["period"]).to eq(period)
    end
  end

  it "aggregates recent activity into the summary and series" do
    create(:solid_loop_event, name: "llm_completion", created_at: 30.minutes.ago)
    create(:solid_loop_event, name: "mcp_tool_call", created_at: 30.minutes.ago)
    create(:solid_loop_loop, agent_class_name: "AgentX", cost: 2.5, tokens_total: 400,
           created_at: 30.minutes.ago)
    create(:solid_loop_loop, status: "failed", cost: 1.0, created_at: 30.minutes.ago)

    payload = get_stats("hour")

    summary = payload["summary"]
    expect(summary["llm_calls"]).to eq(1)
    expect(summary["tool_calls"]).to eq(1)
    expect(summary["cost"]).to eq(3.5)
    expect(summary["failed"]).to eq(1)

    expect(payload["llm_calls"].values.sum).to eq(1)
    expect(payload["tool_calls"].values.sum).to eq(1)
    expect(payload["cost"].values.map(&:to_f).sum).to eq(3.5)
    expect(payload["failed"].values.sum).to eq(1)
    expect(payload["top_agents"]["AgentX"].to_f).to eq(2.5)
    expect(payload["tokens"].first["data"].values.sum).to eq(400)
  end

  it "splits failed loops into agent vs infra in the summary" do
    create(:solid_loop_loop, status: "failed", error_message: "HTTP 403: PII detected",
           created_at: 20.minutes.ago)
    create(:solid_loop_loop, status: "failed", error_message: "AgentBug: broke",
           created_at: 20.minutes.ago)

    summary = get_stats("hour")["summary"]

    expect(summary["failed"]).to eq(2)
    expect(summary["failed_infra"]).to eq(1)
    expect(summary["failed_agent"]).to eq(1)
  end

  it "excludes activity older than the hour interval" do
    create(:solid_loop_event, name: "llm_completion", created_at: 2.days.ago)
    create(:solid_loop_loop, cost: 99.0, created_at: 2.days.ago)

    payload = get_stats("hour")
    expect(payload["summary"]["llm_calls"]).to eq(0)
    expect(payload["summary"]["cost"]).to eq(0.0)
  end
end
