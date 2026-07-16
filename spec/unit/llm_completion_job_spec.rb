require "rails_helper"

RSpec.describe SolidLoop::LlmCompletionJob do
  let(:loop_record) { create(:solid_loop_loop, status: "queued", agent_class_name: "TestAgent") }
  let(:pipeline) { instance_double(SolidLoop::Pipeline) }

  before do
    allow(SolidLoop::Pipeline).to receive(:new).and_return(pipeline)
  end

  it "claims a queued loop with a generation token" do
    expect(pipeline).to receive(:call) do |context|
      expect(context.execution_token).to eq(loop_record.reload.execution_token)
      expect(context.execution_token).to be_present
    end

    described_class.new.perform(loop_record.id)

    expect(loop_record.reload.status).to eq("running")
  end

  it "lets only one duplicate job claim the loop" do
    expect(pipeline).to receive(:call).once

    described_class.new.perform(loop_record.id)
    described_class.new.perform(loop_record.id)
  end
end
