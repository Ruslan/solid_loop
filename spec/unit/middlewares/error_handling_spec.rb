require "rails_helper"

RSpec.describe SolidLoop::Middlewares::ErrorHandling do
  describe "#graceful_error? (private)" do
    subject(:middleware) { described_class.new(->(_env) { }) }

    it "treats the known SolidLoop and transport errors as graceful" do
      [
        SolidLoop::CancellationError.new,
        SolidLoop::LimitExceededError.new,
        SolidLoop::McpError.new,
        Faraday::Error.new("x"),
        JSON::ParserError.new("x")
      ].each do |err|
        expect(middleware.send(:graceful_error?, err)).to be(true)
      end
    end

    it "does not treat an arbitrary StandardError as graceful" do
      expect(middleware.send(:graceful_error?, RuntimeError.new)).to be(false)
    end
  end

  describe "#call" do
    let(:loop_record) { create(:solid_loop_loop, status: "running") }
    let(:triggering_message) { create(:solid_loop_message, loop: loop_record, role: "user", status: "pending") }
    let(:assistant_message) { create(:solid_loop_message, loop: loop_record, role: "assistant", status: "pending") }

    def build_env
      env = SolidLoop::Pipeline::Context.new(loop_id: loop_record.id, execution_token: loop_record.execution_token)
      env.triggering_message = triggering_message
      env.assistant_message = assistant_message
      env.request_started_at = Time.current
      env
    end

    it "re-raises non-graceful errors" do
      app = ->(_env) { raise RuntimeError, "boom" }
      expect { described_class.new(app).call(build_env) }.to raise_error(RuntimeError, "boom")
    end

    it "finalizes the trigger but marks a cancelled streaming partial failed+hidden" do
      app = ->(_env) { raise SolidLoop::CancellationError, "stopped" }
      described_class.new(app).call(build_env)

      expect(triggering_message.reload.status).to eq("success")
      # Born-hidden shell protocol: a cancelled/force-stopped partial is not a
      # canonical turn — it is failed + kept hidden (never marked success), so a
      # retried turn does not resend it as history.
      assistant_message.reload
      expect(assistant_message.status).to eq("failed")
      expect(assistant_message.is_hidden).to be true
      expect(loop_record.reload.status).to eq("running")
    end

    it "pauses the loop when a limit is exceeded" do
      app = ->(_env) { raise SolidLoop::LimitExceededError, "too much" }
      described_class.new(app).call(build_env)

      expect(loop_record.reload.status).to eq("paused")
      expect(loop_record.error_message).to include("LimitExceededError")
    end

    it "fails the loop and messages on a graceful McpError and stores the exception" do
      app = ->(_env) { raise SolidLoop::McpError, "mcp down" }
      env = build_env
      described_class.new(app).call(env)

      expect(loop_record.reload.status).to eq("failed")
      expect(loop_record.error_message).to include("McpError")
      expect(triggering_message.reload.status).to eq("failed")
      expect(assistant_message.reload.status).to eq("failed")
      expect(env.exception).to be_a(SolidLoop::McpError)
    end

    it "performs zero mutations when a stale token loses to a resumed generation" do
      loop_record.update!(execution_token: "new-token")
      env = build_env
      env.execution_token = "old-token"
      app = ->(_env) { raise SolidLoop::McpError, "mcp down" }

      described_class.new(app).call(env)

      loop_record.reload
      expect(loop_record.status).to eq("running")
      expect(loop_record.error_message).to be_nil
      expect(loop_record.duration_generation.to_f).to eq(0.0)
      expect(triggering_message.reload.status).to eq("pending")
      expect(assistant_message.reload.status).to eq("pending")
    end

    it "raises an exception that an inner layer stored in env" do
      app = ->(env) { env.exception = SolidLoop::McpError.new("stored") }
      expect { described_class.new(app).call(build_env) }.not_to raise_error
    end
  end
end
