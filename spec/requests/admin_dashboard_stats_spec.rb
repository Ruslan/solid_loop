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
    %w[period window_label buckets llm_calls tool_calls cost tokens top_agents
       failed loop_statuses throughput summary].each do |key|
      expect(payload).to have_key(key)
    end
    expect(payload["period"]).to eq("hour")
    expect(payload["window_label"]).to eq("last 24 hours")
  end

  it "defaults to the hour period and returns an all-zero series for empty data" do
    payload = get_stats

    expect(payload["llm_calls"].keys).to eq(payload["buckets"])
    expect(payload["llm_calls"].values.uniq).to eq([ 0 ])
    expect(payload["summary"]).to eq(
      "llm_calls" => 0, "tool_calls" => 0, "cost" => 0.0,
      "failed" => 0, "failed_agent" => 0, "failed_infra" => 0
    )
    expect(payload["tokens"].first["name"]).to eq("Tokens")
  end

  # The whole point of the shared axis: a reader must be able to line the panels
  # up against each other, which they cannot do if each chart drops its own
  # quiet buckets.
  it "puts every series on one identical, gap-free, uniquely labelled axis" do
    create(:solid_loop_event, name: "llm_completion", created_at: 90.minutes.ago)
    create(:solid_loop_loop, tokens_total: 250, created_at: 3.hours.ago)

    payload = get_stats("hour")
    buckets = payload["buckets"]

    expect(buckets.size).to eq(24)
    expect(buckets.uniq).to eq(buckets)
    [ payload["llm_calls"], payload["tool_calls"], payload["cost"],
      payload["failed"], payload["tokens"].first["data"] ].each do |series|
      expect(series.keys).to eq(buckets)
    end
  end

  it "labels the window each period reports on" do
    expect(get_stats("day")["window_label"]).to eq("last 30 days")
    expect(get_stats("week")["window_label"]).to eq("last 12 weeks")
  end

  it "falls back to the hour period for an unsupported range" do
    payload = get_stats("month")

    expect(payload["period"]).to eq("hour")
    expect(payload["buckets"].size).to eq(24)
  end

  it "reports loop counts per status and generation throughput" do
    loop_record = create(:solid_loop_loop, status: "running", created_at: 30.minutes.ago)
    create(:solid_loop_loop, status: "failed", created_at: 30.minutes.ago)
    create(:solid_loop_message, loop: loop_record, tps: 24.0, ttft: 0.5, created_at: 30.minutes.ago)

    payload = get_stats("hour")

    expect(payload["loop_statuses"]).to include("running" => 1, "failed" => 1, "paused" => 0)
    expect(payload["throughput"]).to eq(
      "tps" => 24.0, "tps_samples" => 1, "ttft" => 0.5, "ttft_samples" => 1
    )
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
