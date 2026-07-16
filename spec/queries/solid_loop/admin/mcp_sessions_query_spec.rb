require "rails_helper"

RSpec.describe SolidLoop::Admin::McpSessionsQuery, type: :model do
  def result_for(params)
    described_class.new(params).call
  end

  describe "#call" do
    it "returns all sessions ordered by created_at desc by default" do
      old = create(:solid_loop_mcp_session, created_at: 2.days.ago)
      new = create(:solid_loop_mcp_session, created_at: 1.hour.ago)

      expect(result_for({})).to eq([ new, old ])
    end

    it "filters by exact mcp_name" do
      wanted = create(:solid_loop_mcp_session, mcp_name: "filesystem")
      create(:solid_loop_mcp_session, mcp_name: "shell")

      expect(result_for({ mcp_name: "filesystem" })).to eq([ wanted ])
    end

    it "filters by session_id using a case-insensitive partial match" do
      wanted = create(:solid_loop_mcp_session, session_id: "ABC-123-DEF")
      create(:solid_loop_mcp_session, session_id: "zzz-999")

      expect(result_for({ session_id: "abc-123" })).to eq([ wanted ])
    end

    it "ignores blank filters" do
      session = create(:solid_loop_mcp_session)

      expect(result_for({ mcp_name: "", session_id: "  " })).to eq([ session ])
    end
  end
end
