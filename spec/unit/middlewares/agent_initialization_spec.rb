require "rails_helper"

RSpec.describe SolidLoop::Middlewares::AgentInitialization do
  # `max_duration` budgets ACCUMULATED WORK (generation + tools), not wall clock
  # since creation, so downtime between resumes does not consume it.
  describe "the max_duration limit" do
    let(:inner_app) { ->(_env) { } }

    def run_with(loop_record)
      env = SolidLoop::Pipeline::Context.new(loop_id: loop_record.id)
      allow(SolidLoop::McpSessionInitializer).to receive(:call)
      described_class.new(inner_app).call(env)
    end

    it "passes a loop created long ago that has barely worked" do
      loop_record = create(:solid_loop_loop,
                           created_at: 30.days.ago,
                           duration_generation: 5.0,
                           duration_tools: 1.0)

      expect { run_with(loop_record) }.not_to raise_error
    end

    it "trips once accumulated work reaches the budget" do
      loop_record = create(:solid_loop_loop,
                           created_at: 1.minute.ago,
                           duration_generation: 2.hours.to_i.to_f,
                           duration_tools: 0.0)

      expect { run_with(loop_record) }
        .to raise_error(SolidLoop::LimitExceededError, /max_duration/)
    end

    it "counts tool time toward the budget, not just generation" do
      loop_record = create(:solid_loop_loop,
                           duration_generation: 1.hour.to_i.to_f,
                           duration_tools: 1.hour.to_i.to_f)

      expect { run_with(loop_record) }
        .to raise_error(SolidLoop::LimitExceededError, /max_duration/)
    end
  end

  describe SolidLoop::Loop do
    it "#work_duration sums generation and tool time" do
      loop_record = create(:solid_loop_loop, duration_generation: 12.5, duration_tools: 3.25)
      expect(loop_record.work_duration).to eq(15.75)
    end

    it "#work_duration is zero for a fresh loop" do
      expect(create(:solid_loop_loop).work_duration).to eq(0.0)
    end
  end
end
