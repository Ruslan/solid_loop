require "rails_helper"

RSpec.describe SolidLoop::MetricsHelper, type: :helper do
  describe "#sl_duration" do
    it "keeps sub-second precision so a 0.24s tool call is not rounded to nothing" do
      expect(helper.sl_duration(0.004)).to eq("0.004s")
      expect(helper.sl_duration(0.24)).to eq("0.240s")
    end

    it "drops precision as the magnitude grows" do
      expect(helper.sl_duration(2.98)).to eq("2.98s")
      expect(helper.sl_duration(12.42)).to eq("12.4s")
    end

    it "renders minutes and hours instead of a wall of seconds" do
      expect(helper.sl_duration(608.55)).to eq("10m 9s")
      expect(helper.sl_duration(5400)).to eq("1h 30m")
    end

    it "renders an unrecorded duration as a dash rather than inventing 0.00s" do
      expect(helper.sl_duration(nil)).to eq("—")
      expect(helper.sl_duration(0)).to eq("—")
      expect(helper.sl_duration(0.0)).to eq("—")
    end
  end

  describe "#sl_duration_severity" do
    it "judges tool calls on a tight scale" do
      expect(helper.sl_duration_severity(1.0, scale: :tool)).to be_nil
      expect(helper.sl_duration_severity(6.0, scale: :tool)).to eq(:warn)
      expect(helper.sl_duration_severity(40.0, scale: :tool)).to eq(:slow)
    end

    it "judges LLM completions on a looser scale, since a slow local model is normal" do
      expect(helper.sl_duration_severity(40.0, scale: :llm)).to be_nil
      expect(helper.sl_duration_severity(90.0, scale: :llm)).to eq(:warn)
      expect(helper.sl_duration_severity(608.0, scale: :llm)).to eq(:slow)
    end

    it "falls back to the tool scale for an unknown scale" do
      expect(helper.sl_duration_severity(40.0, scale: :nonsense)).to eq(:slow)
    end
  end

  describe "#sl_duration_cell" do
    it "marks a slow call so it is visible while scanning the column" do
      expect(helper.sl_duration_cell(608.55, scale: :llm)).to include("sl-metric--slow", "10m 9s")
    end

    it "does not colour a normal call" do
      cell = helper.sl_duration_cell(0.24, scale: :tool)
      expect(cell).to include("0.240s")
      expect(cell).not_to include("sl-metric--warn")
      expect(cell).not_to include("sl-metric--slow")
    end

    it "renders a missing duration as a muted dash" do
      expect(helper.sl_duration_cell(0)).to include("sl-metric--blank", "—")
    end
  end

  describe "#sl_event_family / #sl_event_badge_class" do
    it "separates the LLM family from the MCP families" do
      expect(helper.sl_event_family("llm_completion")).to eq(:llm)
      expect(helper.sl_event_family("mcp_tool_call")).to eq(:mcp)
      expect(helper.sl_event_family("mcp_initialize")).to eq(:mcp_meta)
      expect(helper.sl_event_family("mcp_list_tools")).to eq(:mcp_meta)
      expect(helper.sl_event_family("something_else")).to eq(:other)
    end

    it "gives each family its own badge class" do
      classes = %w[llm_completion mcp_tool_call mcp_initialize].map { |n| helper.sl_event_badge_class(n) }

      expect(classes).to eq(%w[sl-badge--llm sl-badge--mcp sl-badge--mcp-meta])
      expect(classes.uniq.size).to eq(3)
    end

    it "scales LLM events differently from MCP events" do
      expect(helper.sl_event_duration_scale("llm_completion")).to eq(:llm)
      expect(helper.sl_event_duration_scale("mcp_tool_call")).to eq(:tool)
    end
  end

  describe "#sl_event_status" do
    def status_for(response_data)
      helper.sl_event_status(build(:solid_loop_event, response_data: response_data))
    end

    it "reads a persisted HTTP status and flags a non-2xx" do
      expect(status_for("http_status" => 200)).to include(label: "200", kind: :ok)
      expect(status_for("http_status" => 403)).to include(label: "403", kind: :error)
    end

    it "reports a transport failure that never produced a status" do
      status = status_for("error" => "Faraday::TimeoutError: Net::ReadTimeout")

      expect(status[:kind]).to eq(:error)
      expect(status[:label]).to eq("ERR")
      expect(status[:title]).to include("Net::ReadTimeout")
    end

    it "treats an MCP tool-level isError as a warning, not a transport failure" do
      status = status_for("jsonrpc" => "2.0", "result" => { "isError" => true, "content" => [] })

      expect(status[:kind]).to eq(:warn)
      expect(status[:label]).to eq("TOOL ERR")
    end

    it "treats a recorded response with no status as a 200" do
      expect(status_for("choices" => [])).to include(label: "200", kind: :ok)
    end

    it "reports an event with no response recorded as unknown rather than as a success" do
      expect(status_for({})).to include(label: "—", kind: :unknown)
    end

    it "survives a non-hash response payload" do
      event = build(:solid_loop_event)
      allow(event).to receive(:response_data).and_return("boom")

      expect(helper.sl_event_status(event)).to include(kind: :unknown)
    end

    it "truncates a novel-length error into a tooltip-sized string" do
      status = status_for("error" => "x" * 500)

      expect(status[:title].length).to eq(300)
    end
  end

  describe "#sl_time_ago" do
    it "renders compact relative ages" do
      expect(helper.sl_time_ago(Time.current)).to eq("just now")
      expect(helper.sl_time_ago(30.seconds.ago)).to eq("30s ago")
      expect(helper.sl_time_ago(14.minutes.ago)).to eq("14m ago")
      expect(helper.sl_time_ago(3.hours.ago)).to eq("3h ago")
      expect(helper.sl_time_ago(2.days.ago)).to eq("2d ago")
      expect(helper.sl_time_ago(nil)).to eq("—")
    end
  end

  describe "#sl_idle_severity" do
    it "flags an active loop that has not been written for a while" do
      loop_record = build(:solid_loop_loop, status: "running")

      expect(helper.sl_idle_severity(loop_record, at: 1.minute.ago)).to be_nil
      expect(helper.sl_idle_severity(loop_record, at: 7.minutes.ago)).to eq(:warn)
      expect(helper.sl_idle_severity(loop_record, at: 40.minutes.ago)).to eq(:slow)
    end

    it "never flags a terminal loop, which is supposed to be idle" do
      %w[completed failed paused].each do |status|
        loop_record = build(:solid_loop_loop, status: status)

        expect(helper.sl_idle_severity(loop_record, at: 2.days.ago)).to be_nil
      end
    end
  end

  describe "#sl_tokens" do
    it "delimits large counts and blanks a zero" do
      expect(helper.sl_tokens(56626)).to eq("56,626")
      expect(helper.sl_tokens(0)).to eq("—")
      expect(helper.sl_tokens(nil)).to eq("—")
    end
  end

  describe "#sl_truncated_id / #sl_copyable_id" do
    let(:session_id) { "mcp-session-1b8b20a0-10a3-44c7-8fe2-2565a3e70fa8" }

    it "keeps the recognisable head and tail of a long identifier" do
      truncated = helper.sl_truncated_id(session_id)

      expect(truncated).to start_with("mcp-session-1b8b20a0")
      expect(truncated).to end_with("e70fa8")
      expect(truncated.length).to be < session_id.length
    end

    it "leaves a short identifier alone" do
      expect(helper.sl_truncated_id("short-id")).to eq("short-id")
    end

    it "carries the full value on the copy button so nothing is lost by truncating" do
      markup = helper.sl_copyable_id(session_id)

      expect(markup).to include("data-clipboard=\"#{session_id}\"")
      expect(markup).to include("title=\"#{session_id}\"")
    end
  end
end
