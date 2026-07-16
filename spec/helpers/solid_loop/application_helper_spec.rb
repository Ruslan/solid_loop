require "rails_helper"

RSpec.describe SolidLoop::ApplicationHelper, type: :helper do
  describe "#sl_money" do
    it "renders zero as $0.00" do
      expect(helper.sl_money(0)).to eq("$0.00")
      expect(helper.sl_money(nil)).to eq("$0.00")
    end

    it "uses two decimal places for amounts of a cent or more" do
      expect(helper.sl_money(0.09)).to eq("$0.09")
      expect(helper.sl_money(1.2345)).to eq("$1.23")
      expect(helper.sl_money(12)).to eq("$12.00")
    end

    it "keeps significant digits for sub-cent amounts so they are not $0.00" do
      expect(helper.sl_money(0.0248)).to eq("$0.025")
      expect(helper.sl_money(0.00029)).to eq("$0.00029")
    end

    it "never collapses a tiny non-zero amount to $0.00" do
      expect(helper.sl_money(0.0000004)).not_to eq("$0.00")
    end
  end

  describe ".classify_failure" do
    it "classifies HTTP error envelopes as infra" do
      expect(described_class.classify_failure('HTTP 403: {"error":"PII detected"}')).to eq(:infra)
      expect(described_class.classify_failure("HTTP 500: upstream error")).to eq(:infra)
    end

    it "classifies transport/parse/redaction failures as infra" do
      expect(described_class.classify_failure("Faraday::ConnectionFailed: reset")).to eq(:infra)
      expect(described_class.classify_failure("JSON::ParserError: unexpected token")).to eq(:infra)
      expect(described_class.classify_failure("invalid_json_after_redaction")).to eq(:infra)
      expect(described_class.classify_failure("connection refused")).to eq(:infra)
    end

    it "classifies other terminal errors as agent failures" do
      expect(described_class.classify_failure("Stopped by admin UI")).to eq(:agent)
      expect(described_class.classify_failure("SomeToolError: bad input")).to eq(:agent)
    end

    it "does not mislabel an agent-side code bug that mentions network words as infra" do
      expect(described_class.classify_failure("NoMethodError: undefined method 'timeout' for nil")).to eq(:agent)
      expect(described_class.classify_failure("ArgumentError: connection reset expected")).to eq(:agent)
    end

    it "still classifies an HTTP envelope even with leading whitespace" do
      expect(described_class.classify_failure("  HTTP 500: upstream error")).to eq(:infra)
    end

    it "treats a blank error message as an agent failure" do
      expect(described_class.classify_failure(nil)).to eq(:agent)
      expect(described_class.classify_failure("")).to eq(:agent)
    end
  end

  describe "#sl_failure_kind" do
    it "returns nil for non-failed loops" do
      loop = build(:solid_loop_loop, status: "completed")
      expect(helper.sl_failure_kind(loop)).to be_nil
    end

    it "classifies a failed loop's terminal error" do
      infra = build(:solid_loop_loop, status: "failed", error_message: "HTTP 403: PII detected")
      agent = build(:solid_loop_loop, status: "failed", error_message: "ToolError: nope")
      expect(helper.sl_failure_kind(infra)).to eq(:infra)
      expect(helper.sl_failure_kind(agent)).to eq(:agent)
    end
  end

  describe "#sl_failure_reason" do
    it "returns nil when there is no error message" do
      expect(helper.sl_failure_reason(build(:solid_loop_loop))).to be_nil
    end

    it "collapses whitespace and truncates long reasons" do
      loop = build(:solid_loop_loop, error_message: "HTTP 500:\n  #{'x' * 300}")
      reason = helper.sl_failure_reason(loop, limit: 50)
      expect(reason.length).to eq(50)
      expect(reason).to end_with("…")
      expect(reason).not_to include("\n")
    end
  end

  describe "#sl_subject_link" do
    around do |example|
      previous = SolidLoop.subject_resolver
      example.run
      SolidLoop.subject_resolver = previous
    end

    it "degrades to plain 'Type #id' text when no resolver is configured" do
      SolidLoop.subject_resolver = nil
      loop = build(:solid_loop_loop, subject_type: "User", subject_id: 2)
      expect(helper.sl_subject_link(loop)).to eq("User #2")
    end

    it "links via a resolver returning a url" do
      SolidLoop.subject_resolver = ->(_loop) { "/users/2" }
      loop = build(:solid_loop_loop, subject_type: "User", subject_id: 2)
      html = helper.sl_subject_link(loop)
      expect(html).to include('href="/users/2"')
      expect(html).to include("User #2")
    end

    it "uses a resolver-supplied richer label" do
      SolidLoop.subject_resolver = ->(_loop) { { url: "/users/2", label: "Ada Lovelace" } }
      loop = build(:solid_loop_loop, subject_type: "User", subject_id: 2)
      html = helper.sl_subject_link(loop)
      expect(html).to include("Ada Lovelace")
      expect(html).to include('href="/users/2"')
    end

    it "degrades gracefully if the resolver raises" do
      SolidLoop.subject_resolver = ->(_loop) { raise "boom" }
      loop = build(:solid_loop_loop, subject_type: "User", subject_id: 2)
      expect(helper.sl_subject_link(loop)).to eq("User #2")
    end

    it "returns nil when the loop has no subject" do
      expect(helper.sl_subject_link(build(:solid_loop_loop))).to be_nil
    end
  end
end
