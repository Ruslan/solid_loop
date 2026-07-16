require "rails_helper"

RSpec.describe "Test infrastructure smoke test" do
  it "loads Rails and connects to the database" do
    expect(Rails.env).to eq("test")
    expect(ActiveRecord::Base.connection).to be_active
  end

  it "has SolidLoop migrations applied" do
    expect(ActiveRecord::Base.connection.table_exists?("solid_loop_loops")).to be true
    expect(ActiveRecord::Base.connection.table_exists?("solid_loop_messages")).to be true
  end

  it "creates a SolidLoop::Loop via factory" do
    loop_record = create(:solid_loop_loop)
    expect(loop_record).to be_persisted
    expect(loop_record.status).to eq("init")
  end

  it "creates a SolidLoop::Message via factory" do
    message = create(:solid_loop_message)
    expect(message).to be_persisted
    expect(message.role).to eq("user")
  end

  describe TestAgent do
    let(:loop_record) { create(:solid_loop_loop) }
    let(:agent)       { TestAgent.new(loop_record) }

    it "reads llm_provider from ENV" do
      stub_const("ENV", ENV.to_h.merge(
        "TEST_LLM_URL"  => "http://custom-llm.local",
        "TEST_API_TOKEN" => "custom-token",
        "TEST_LLM_MODEL" => "custom-model"
      ))
      expect(agent.llm_provider).to eq(
        base_url:       "http://custom-llm.local",
        api_token:      "custom-token",
        model:          "custom-model",
        llm_model_name: "custom-model"
      )
    end

    it "has MCP configured with the right tools" do
      expect(agent.mcps.size).to eq(2)
      expect(agent.mcps.first[:tools]).to eq(%w[list_files read_file write_file shell])
      expect(agent.mcps.last[:toolset]).to eq(TaskTools)
    end

    it "refresh_mcp_tools? is true when no tools exist" do
      expect(agent.refresh_mcp_tools?).to be true
    end
  end
end
