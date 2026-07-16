require "rails_helper"

RSpec.describe SolidLoop::Middlewares::ResponseParsing do
  subject(:middleware) { described_class.new(->(_env) { }) }

  describe "#json_error_pointer (private)" do
    it "returns nil for blank arguments" do
      err = JSON::ParserError.new("unexpected token at column 3")
      expect(middleware.send(:json_error_pointer, "", err)).to be_nil
    end

    it "returns nil when the error message has no column offset" do
      err = JSON::ParserError.new("unexpected token")
      expect(middleware.send(:json_error_pointer, "{bad", err)).to be_nil
    end

    it "builds a caret pointer at the reported column" do
      err = JSON::ParserError.new("unexpected token at column 4")
      expect(middleware.send(:json_error_pointer, "{bad}", err)).to eq("   ^")
    end
  end

  describe "#build_invalid_tool_call_message (private)" do
    it "describes the rejected tool call with the raw arguments and error" do
      err = JSON::ParserError.new("unexpected token at column 2")
      tc = { "id" => "1", "function" => { "name" => "do_thing", "arguments" => "{bad" } }

      msg = middleware.send(:build_invalid_tool_call_message, tc, err)

      expect(msg).to include("Tool call rejected: `do_thing`")
      expect(msg).to include("were not valid JSON")
      expect(msg).to include("{bad")
      expect(msg).to include("unexpected token at column 2")
    end

    it "labels the function as unknown_tool and shows (empty) when arguments are missing" do
      err = JSON::ParserError.new("boom")
      tc = { "id" => "1", "function" => {} }

      msg = middleware.send(:build_invalid_tool_call_message, tc, err)
      expect(msg).to include("Tool call rejected: `unknown_tool`")
      expect(msg).to include("(empty)")
    end
  end

  describe "#process_tool_calls (private)" do
    include ActiveJob::TestHelper

    let(:loop_record) { create(:solid_loop_loop, status: "running") }
    let(:assistant_message) { create(:solid_loop_message, loop: loop_record, role: "assistant", content: "ok") }
    let(:env) { SolidLoop::Pipeline::Context.new(loop_id: loop_record.id, execution_token: loop_record.execution_token) }

    around do |example|
      old = ActiveJob::Base.queue_adapter
      ActiveJob::Base.queue_adapter = :test
      example.run
      ActiveJob::Base.queue_adapter = old
    end

    before { env.agent = loop_record.agent }

    let(:three_calls) do
      [
        { "id" => "call_1", "function" => { "name" => "list_files", "arguments" => { "path" => "/" }.to_json } },
        { "id" => "call_2", "function" => { "name" => "read_file", "arguments" => { "path" => "/a" }.to_json } },
        { "id" => "call_3", "function" => { "name" => "read_file", "arguments" => { "path" => "/b" }.to_json } }
      ]
    end

    it "persists valid tool calls and enqueues every call at once in parallel mode" do
      expect {
        middleware.send(:process_tool_calls, env, assistant_message, three_calls)
      }.to have_enqueued_job(SolidLoop::ToolExecutionJob).exactly(3).times

      persisted = assistant_message.tool_calls.reload.ordered
      expect(persisted.map(&:function_name)).to eq(%w[list_files read_file read_file])

      dispatched_ids = enqueued_jobs.select { |job| job[:job] == SolidLoop::ToolExecutionJob }.map { |job| job[:args].first }
      expect(dispatched_ids).to match_array(persisted.map(&:id))
    end

    it "enqueues only the first call in model order in sequential mode" do
      loop_record.update!(state: { "sequential_tool_calls" => true })
      env.agent = loop_record.agent

      expect {
        middleware.send(:process_tool_calls, env, assistant_message, three_calls)
      }.to have_enqueued_job(SolidLoop::ToolExecutionJob).exactly(:once)

      persisted = assistant_message.tool_calls.reload.ordered
      expect(enqueued_jobs.last[:args].first).to eq(persisted.first.id)
    end

    it "enqueues tool jobs inside the persistence transaction (atomic dispatch)" do
      depth_outside = ActiveRecord::Base.connection.open_transactions
      depth_during = nil
      allow(SolidLoop::ToolExecutionJob).to receive(:perform_later).and_wrap_original do |orig, *args|
        depth_during = ActiveRecord::Base.connection.open_transactions
        orig.call(*args)
      end

      middleware.send(:process_tool_calls, env, assistant_message, three_calls)

      expect(depth_during).to be > depth_outside
    end

    it "rolls back persisted tool calls when the dispatch cannot be enqueued" do
      allow(SolidLoop::ToolExecutionJob).to receive(:perform_later).and_raise(RuntimeError, "backend down")

      expect {
        middleware.send(:process_tool_calls, env, assistant_message, three_calls)
      }.to raise_error(RuntimeError, "backend down")

      expect(assistant_message.tool_calls.reload).to be_empty
    end

    it "does not enqueue continuation when a concurrent pause wins" do
      loop_record.update!(status: "paused")
      tool_calls = [ { "id" => "bad_1", "function" => { "name" => "list_files", "arguments" => "{bad" } } ]

      expect {
        middleware.send(:process_tool_calls, env, assistant_message, tool_calls)
      }.not_to have_enqueued_job(SolidLoop::LlmCompletionJob)

      expect(loop_record.reload.status).to eq("paused")
    end

    it "creates a tool error message and re-queues an LLM completion for invalid JSON" do
      tool_calls = [
        { "id" => "bad_1", "function" => { "name" => "list_files", "arguments" => "{not valid" } }
      ]

      expect {
        middleware.send(:process_tool_calls, env, assistant_message, tool_calls)
      }.to have_enqueued_job(SolidLoop::LlmCompletionJob).with(loop_record.id)

      expect(assistant_message.tool_calls.reload).to be_empty
      tool_msg = loop_record.messages.reload.find { |m| m.role == "tool" }
      expect(tool_msg.content).to include("Tool call rejected: `list_files`")
      expect(loop_record.reload.status).to eq("queued")
    end
  end

  describe "#process_result (private)" do
    include ActiveJob::TestHelper

    let(:loop_record) do
      create(:solid_loop_loop, status: "running", execution_token: "current-token")
    end
    let(:triggering_message) { create(:solid_loop_message, loop: loop_record, role: "user", status: "pending") }

    around do |example|
      old = ActiveJob::Base.queue_adapter
      ActiveJob::Base.queue_adapter = :test
      example.run
      ActiveJob::Base.queue_adapter = old
    end

    def build_env(token, metadata: {}, model_config: { model: "cfg-model" }, assistant_message: nil)
      env = SolidLoop::Pipeline::Context.new(loop_id: loop_record.id)
      env.agent = loop_record.agent
      env.execution_token = token
      env.triggering_message = triggering_message
      env.model_config = model_config
      env.assistant_message = assistant_message
      env.normalized_data = {
        content: "Working on it.",
        tool_calls: [
          { "id" => "call_1", "function" => { "name" => "list_files", "arguments" => "{}" } }
        ],
        usage: { tokens_prompt: 5, tokens_completion: 7, tokens_total: 12, tokens_prompt_cached: 0, tps: 0.0, cost: 0.0 },
        metadata: metadata
      }
      env
    end

    it "persists the turn and dispatches when the generation token matches" do
      expect {
        middleware.send(:process_result, build_env("current-token"))
      }.to have_enqueued_job(SolidLoop::ToolExecutionJob).exactly(:once)

      assistant = loop_record.messages.where(role: :assistant).order(:id).last
      expect(assistant.content).to eq("Working on it.")
      expect(assistant.tool_calls.count).to eq(1)
      expect(triggering_message.reload.status).to eq("success")
      expect(loop_record.reload.step_count).to eq(1)
    end

    it "stamps the configured model onto the assistant message metadata (non-streaming create path)" do
      middleware.send(:process_result, build_env("current-token"))

      assistant = loop_record.messages.where(role: :assistant).order(:id).last
      expect(assistant.metadata["model"]).to eq("cfg-model")
    end

    it "prefers the provider-echoed model from the dialect over the configured model" do
      env = build_env("current-token", metadata: { "model" => "served-by-provider" })
      middleware.send(:process_result, env)

      assistant = loop_record.messages.where(role: :assistant).order(:id).last
      expect(assistant.metadata["model"]).to eq("served-by-provider")
    end

    it "stamps the model onto a pre-created streaming assistant shell (update path)" do
      shell = loop_record.messages.create!(role: "assistant", status: "processing", content: "", metadata: {})
      env = build_env("current-token", assistant_message: shell)

      middleware.send(:process_result, env)

      expect(shell.reload.metadata["model"]).to eq("cfg-model")
    end

    it "does not stamp a model when neither the response nor model_config provide one" do
      env = build_env("current-token", model_config: {})
      middleware.send(:process_result, env)

      assistant = loop_record.messages.where(role: :assistant).order(:id).last
      expect(assistant.metadata).not_to have_key("model")
    end

    def build_final_env(token)
      env = SolidLoop::Pipeline::Context.new(loop_id: loop_record.id)
      env.agent = loop_record.agent
      env.execution_token = token
      env.triggering_message = triggering_message
      env.model_config = { model: "cfg-model" }
      env.normalized_data = {
        content: "All done.",
        tool_calls: [],
        usage: { tokens_prompt: 5, tokens_completion: 7, tokens_total: 12, tokens_prompt_cached: 0, tps: 0.0, cost: 0.0 },
        metadata: {}
      }
      env
    end

    it "completes the loop on a final (no-tool-call) response when there is no pending steering" do
      middleware.send(:process_result, build_final_env("current-token"))

      loop_record.reload
      expect(loop_record.status).to eq("completed")
      expect(loop_record.execution_token).to be_nil
    end

    it "requeues instead of completing when steering arrived while the final response was in flight" do
      # Steering enqueued (a hidden, pending user message) before the final,
      # no-tool-call response lands. Completing here would strand it forever.
      steer = loop_record.enqueue_user_message("actually, keep going")

      expect {
        middleware.send(:process_result, build_final_env("current-token"))
      }.to have_enqueued_job(SolidLoop::LlmCompletionJob).with(loop_record.id).exactly(:once)

      loop_record.reload
      expect(loop_record.status).to eq("queued")
      expect(loop_record.execution_token).to be_nil
      # The steering message is NOT stranded — it is still pending, awaiting the
      # next turn's build_messages to drain and deliver it.
      expect(loop_record.pending_user_messages.pluck(:id)).to eq([ steer.id ])
    end

    it "does not requeue-and-complete both: a stale token performs zero mutations even with pending steering" do
      loop_record.enqueue_user_message("late steer")

      expect {
        middleware.send(:process_result, build_final_env("stale-token"))
      }.not_to have_enqueued_job

      loop_record.reload
      expect(loop_record.status).to eq("running")
      expect(loop_record.execution_token).to eq("current-token")
    end

    it "performs zero mutations for a stale generation token" do
      expect {
        middleware.send(:process_result, build_env("stale-token"))
      }.not_to have_enqueued_job

      loop_record.reload
      expect(loop_record.messages.where(role: :assistant)).to be_empty
      expect(loop_record.messages.count).to eq(1) # only the triggering user message
      expect(triggering_message.reload.status).to eq("pending")
      expect(loop_record.step_count).to eq(0)
      expect(loop_record.tokens_total).to eq(0)
      expect(loop_record.status).to eq("running")
      expect(loop_record.execution_token).to eq("current-token")
    end

    it "performs zero mutations when the loop was paused meanwhile" do
      loop_record.update!(status: "paused", execution_token: nil)

      expect {
        middleware.send(:process_result, build_env("current-token"))
      }.not_to have_enqueued_job

      loop_record.reload
      expect(loop_record.messages.where(role: :assistant)).to be_empty
      expect(triggering_message.reload.status).to eq("pending")
      expect(loop_record.status).to eq("paused")
    end
  end

  describe "#handle_error (private)" do
    let(:loop_record) { create(:solid_loop_loop, status: "running") }
    let(:triggering_message) { create(:solid_loop_message, loop: loop_record, role: "user", status: "pending") }

    def build_env(response)
      env = SolidLoop::Pipeline::Context.new(loop_id: loop_record.id, execution_token: loop_record.execution_token)
      env.triggering_message = triggering_message
      env.response = response
      env.request_started_at = Time.current
      env
    end

    it "marks the loop failed on a generic HTTP error" do
      response = double("response", status: 500, body: "internal error")
      env = build_env(response)

      middleware.send(:handle_error, env)

      expect(loop_record.reload.status).to eq("failed")
      expect(loop_record.error_message).to include("HTTP 500")
      expect(triggering_message.reload.status).to eq("failed")
    end

    it "completes the loop gracefully on a context-length error" do
      response = double("response", status: 400, body: "This model's maximum context length is 8192 tokens")
      env = build_env(response)

      middleware.send(:handle_error, env)

      expect(loop_record.reload.status).to eq("completed")
      expect(loop_record.error_message).to include("Context limit reached")
      expect(triggering_message.reload.status).to eq("success")
    end

    it "serializes a hash body into JSON in the error message" do
      response = double("response", status: 503, body: { error: "overloaded" })
      env = build_env(response)

      middleware.send(:handle_error, env)
      expect(loop_record.reload.error_message).to include("overloaded")
    end

    it "does not overwrite a concurrent pause" do
      response = double("response", status: 500, body: "internal error")
      env = build_env(response)
      loop_record.update!(status: "paused")

      middleware.send(:handle_error, env)

      expect(loop_record.reload.status).to eq("paused")
    end

    it "does not let a stale execution token fail a resumed generation (zero mutations)" do
      response = double("response", status: 500, body: "old worker error")
      loop_record.update!(execution_token: "new-token")
      env = build_env(response)
      env.execution_token = "old-token"

      middleware.send(:handle_error, env)

      loop_record.reload
      expect(loop_record.status).to eq("running")
      expect(loop_record.error_message).to be_nil
      expect(triggering_message.reload.status).to eq("pending")
      expect(loop_record.step_count).to eq(0)
      expect(loop_record.duration_generation.to_f).to eq(0.0)
    end
  end
end
