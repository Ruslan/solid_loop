require "rails_helper"

RSpec.describe SolidLoop::Admin::McpToolsQuery, type: :model do
  def result_for(params)
    described_class.new(params).call
  end

  describe "#call" do
    it "returns all tools ordered by created_at desc by default" do
      old = create(:solid_loop_mcp_tool, created_at: 2.days.ago)
      new = create(:solid_loop_mcp_tool, created_at: 1.hour.ago)

      expect(result_for({})).to eq([ new, old ])
    end

    it "filters by name" do
      wanted = create(:solid_loop_mcp_tool, name: "read_file")
      create(:solid_loop_mcp_tool, name: "write_file")

      expect(result_for({ name: "read_file" })).to eq([ wanted ])
    end

    it "filters by mcp_session_id" do
      session = create(:solid_loop_mcp_session)
      wanted = create(:solid_loop_mcp_tool, mcp_session: session)
      create(:solid_loop_mcp_tool)

      expect(result_for({ mcp_session_id: session.id.to_s })).to eq([ wanted ])
    end

    it "ignores blank filters" do
      tool = create(:solid_loop_mcp_tool)

      expect(result_for({ name: "", mcp_session_id: nil })).to eq([ tool ])
    end
  end
end
