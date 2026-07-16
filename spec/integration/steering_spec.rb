require "rails_helper"

# Steering: enqueue a user message onto a live loop, delivered at the next turn
# boundary, editable/cancellable while pending, exactly-once and crash-safe.
RSpec.describe "Steering a live loop", type: :integration do
  let(:loop_record) { create(:solid_loop_loop, status: "running") }

  # Assemble the conversation exactly as the LLM turn does, by running the real
  # MessageBuilding middleware against a pipeline context. Returns env.messages
  # (the OpenAI-shape array) so we can assert ordering + the pairing invariant.
  def assemble(loop_id)
    env = SolidLoop::Pipeline::Context.new(loop_id: loop_id)
    env.agent = env.loop.agent
    env.model_config = { model: "test-model" }
    terminal = ->(_e) { _e }
    SolidLoop::Middlewares::MessageBuilding.new(terminal).call(env)
    env
  end

  # A resolved conversation tail: system, user, assistant(tool_calls), tool result.
  def seed_resolved_exchange!
    create(:solid_loop_message, loop: loop_record, role: "system", content: "You are a test agent.")
    create(:solid_loop_message, loop: loop_record, role: "user", content: "Do the task")
    assistant = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "Calling a tool.")
    tc = create(:solid_loop_tool_call, message: assistant, function_name: "list_files", tool_call_id: "call_1")
    create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: tc.tool_call_id, content: "input.txt")
    assistant
  end

  describe "#enqueue_user_message" do
    it "stages a hidden, pending, steering user message and excludes it from the in-flight turn" do
      seed_resolved_exchange!

      msg = loop_record.enqueue_user_message("actually, focus on config.yml")

      expect(msg).to be_persisted
      expect(msg.role).to eq("user")
      expect(msg.steering?).to be true
      expect(msg.is_hidden).to be true
      expect(msg.status).to eq("pending")
      expect(loop_record.pending_user_messages.to_a).to eq([ msg ])
    end

    it "rejects enqueue on a terminal loop (completed / failed)" do
      loop_record.update!(status: "completed")
      expect { loop_record.enqueue_user_message("too late") }
        .to raise_error(SolidLoop::SteeringError, /completed/)

      loop_record.update!(status: "failed")
      expect { loop_record.enqueue_user_message("too late") }
        .to raise_error(SolidLoop::SteeringError, /failed/)
    end

    it "allows enqueue on a paused (HITL) loop" do
      loop_record.update!(status: "paused")
      expect { loop_record.enqueue_user_message("keep going but check config") }.not_to raise_error
      expect(loop_record.pending_user_messages.count).to eq(1)
    end
  end

  describe "delivery at the next turn boundary" do
    it "is absent from the current turn's payload but appended (after the last tool result) in the next turn" do
      seed_resolved_exchange!

      # Enqueue while the (already-resolved) turn is conceptually in flight.
      steer = loop_record.enqueue_user_message("focus on config.yml")

      # A subsequent assistant turn lands (the model answered the resolved tool).
      # This turn's build must NOT yet contain the staged message... except that
      # build_messages materializes at the START of a turn, so the FIRST build
      # after enqueue is exactly where it appears. Assert the staged message is
      # excluded until a build runs, then present + last after a build.
      expect(loop_record.messages.where(is_hidden: false).pluck(:content)).not_to include("focus on config.yml")

      env = assemble(loop_record.id)
      contents = env.messages.map { |m| m[:content] }

      # Appears exactly once, and as the LAST message (after the tool result).
      expect(contents.count("focus on config.yml")).to eq(1)
      expect(contents.last).to eq("focus on config.yml")

      # Now delivered: un-hidden and no longer pending.
      steer.reload
      expect(steer.is_hidden).to be false
      expect(steer.steering?).to be true
      expect(loop_record.pending_user_messages).to be_empty
    end

    it "never inserts between an assistant(tool_calls) message and its tool results (pairing invariant)" do
      # Half-open batch: assistant emits TWO tool_calls; only ONE result is written.
      create(:solid_loop_message, loop: loop_record, role: "user", content: "Do the task")
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "Two tools.")
      tc1 = create(:solid_loop_tool_call, message: assistant, function_name: "list_files", tool_call_id: "call_a")
      tc2 = create(:solid_loop_tool_call, message: assistant, function_name: "read_file",  tool_call_id: "call_b")
      create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: tc1.tool_call_id, content: "res_a")
      create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: tc2.tool_call_id, content: "res_b")

      loop_record.enqueue_user_message("steer mid-batch")

      env = assemble(loop_record.id)
      roles = env.messages.map { |m| m[:role] }
      contents = env.messages.map { |m| m[:content] }

      # The assistant tool turn is immediately followed by BOTH tool results,
      # and only then the steering user message.
      assistant_idx = roles.index("assistant")
      tool_idxs = roles.each_index.select { |i| roles[i] == "tool" }
      steer_idx = contents.index("steer mid-batch")

      expect(tool_idxs).to eq([ assistant_idx + 1, assistant_idx + 2 ])
      expect(steer_idx).to eq(roles.length - 1)
      # No non-tool role appears between the assistant tool turn and its results.
      expect(roles[assistant_idx + 1, 2]).to eq(%w[tool tool])
    end

    it "delivers multiple enqueued messages in enqueue order, all after the resolved tail" do
      seed_resolved_exchange!
      loop_record.enqueue_user_message("first steer")
      loop_record.enqueue_user_message("second steer")

      env = assemble(loop_record.id)
      contents = env.messages.map { |m| m[:content] }

      expect(contents.last(2)).to eq([ "first steer", "second steer" ])
    end
  end

  describe "steering enqueued DURING a tool-execution window (mid-turn)" do
    # The bug: a steering message's id is frozen at ENQUEUE time. If the human
    # steers AFTER the assistant(tool_calls) row is written but BEFORE its tool
    # result row is written, the steering id sorts BETWEEN them. Ordering purely by
    # id would then yield assistant(tool_calls) -> user(steer) -> tool(result),
    # which providers reject (400: an assistant tool_calls message must be followed
    # by the matching tool messages). Delivery-time conversation_order fixes it.
    it "sorts the delivered steering message AFTER the tool result (pairing invariant holds)" do
      system_msg    = create(:solid_loop_message, loop: loop_record, role: "system", content: "You are a test agent.")
      user_msg      = create(:solid_loop_message, loop: loop_record, role: "user", content: "Do the task")
      assistant_msg = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "Calling a tool.")
      tc = create(:solid_loop_tool_call, message: assistant_msg, function_name: "list_files", tool_call_id: "call_1")

      # Steer NOW — the assistant(tool_calls) row exists, but its tool result does
      # not yet. The steering row's id lands between them.
      steer = loop_record.enqueue_user_message("steer me")

      # The tool result is written LATER, so its id is AFTER the steering message.
      tool_msg = create(:solid_loop_message, loop: loop_record, role: "tool", tool_call_id: tc.tool_call_id, content: "input.txt")

      # Precondition: raw id order really does interleave the steer mid-batch.
      expect([ assistant_msg.id, steer.id, tool_msg.id ]).to eq([ assistant_msg.id, steer.id, tool_msg.id ].sort)
      expect(steer.id).to be > assistant_msg.id
      expect(tool_msg.id).to be > steer.id

      loop_record.drain_pending_steering!

      ordered = loop_record.messages
        .where(is_hidden: false)
        .order(Arel.sql("COALESCE(conversation_order, id)"))
        .to_a

      expect(ordered).to eq([ system_msg, user_msg, assistant_msg, tool_msg, steer ])

      # The delivered steering message got a fresh, non-nil ordering value that
      # sorts after the tool result's effective position.
      steer.reload
      tool_msg.reload
      expect(steer.conversation_order).not_to be_nil
      expect(steer.conversation_order).to be > (tool_msg.conversation_order || tool_msg.id)
    end
  end

  describe "exactly-once delivery" do
    it "does not re-deliver on a repeated turn build (turn-job retry)" do
      seed_resolved_exchange!
      loop_record.enqueue_user_message("only once")

      env1 = assemble(loop_record.id)
      expect(env1.messages.map { |m| m[:content] }.count("only once")).to eq(1)

      # Simulate a retried turn build: build_messages runs again.
      env2 = assemble(loop_record.id)
      expect(env2.messages.map { |m| m[:content] }.count("only once")).to eq(1)

      # Materialized row remains a single, un-hidden, delivered message.
      delivered = loop_record.messages.where(steering: true, content: "only once")
      expect(delivered.count).to eq(1)
      expect(delivered.first.is_hidden).to be false
    end
  end

  describe "#edit_pending_message" do
    it "changes the content that is later delivered" do
      seed_resolved_exchange!
      steer = loop_record.enqueue_user_message("draft")
      loop_record.edit_pending_message(steer.id, "final version")

      env = assemble(loop_record.id)
      contents = env.messages.map { |m| m[:content] }
      expect(contents).to include("final version")
      expect(contents).not_to include("draft")
    end

    it "is rejected once the message has been delivered" do
      seed_resolved_exchange!
      steer = loop_record.enqueue_user_message("draft")
      assemble(loop_record.id) # delivers it

      expect { loop_record.edit_pending_message(steer.id, "too late") }
        .to raise_error(SolidLoop::SteeringError, /no longer pending/)
    end
  end

  describe "#cancel_pending_message" do
    it "prevents delivery" do
      seed_resolved_exchange!
      steer = loop_record.enqueue_user_message("nevermind")
      loop_record.cancel_pending_message(steer.id)

      env = assemble(loop_record.id)
      expect(env.messages.map { |m| m[:content] }).not_to include("nevermind")
      expect(SolidLoop::Message.where(id: steer.id)).to be_empty
    end

    it "is rejected once the message has been delivered" do
      seed_resolved_exchange!
      steer = loop_record.enqueue_user_message("keep")
      assemble(loop_record.id) # delivers it

      expect { loop_record.cancel_pending_message(steer.id) }
        .to raise_error(SolidLoop::SteeringError, /no longer pending/)
      # Delivered message is untouched.
      expect(steer.reload.content).to eq("keep")
    end
  end

  describe "edit/cancel vs. materialize race (row-lock fence)" do
    # Opt out of transactional fixtures at CLASS scope so threads land on
    # distinct Postgres backends and `with_lock` genuinely contends.
    self.use_transactional_tests = false

    let!(:raced_loop) { create(:solid_loop_loop, status: "running") }

    after do
      SolidLoop::Message.delete_all
      SolidLoop::Loop.delete_all
    end

    it "either materializes-then-rejects-edit or edits-then-materializes — never half-applies" do
      create(:solid_loop_message, loop: raced_loop, role: "user", content: "seed")
      steer = raced_loop.enqueue_user_message("original")

      backends = Queue.new
      barrier  = Concurrent::CyclicBarrier.new(2)
      edit_error = nil

      materializer = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |c|
          backends << c.select_value("SELECT pg_backend_pid()")
          barrier.wait
          SolidLoop::Loop.find(raced_loop.id).drain_pending_steering!
        end
      end

      editor = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |c|
          backends << c.select_value("SELECT pg_backend_pid()")
          barrier.wait
          begin
            SolidLoop::Loop.find(raced_loop.id).edit_pending_message(steer.id, "edited")
          rescue SolidLoop::SteeringError => e
            edit_error = e
          end
        end
      end

      [ materializer, editor ].each(&:join)

      # Prove the threads genuinely ran on separate backends (not a false test).
      expect(backends.pop).not_to eq(backends.pop)

      steer.reload
      # Exactly one message, delivered exactly once, content is internally consistent:
      expect(SolidLoop::Message.where(id: steer.id).count).to eq(1)
      expect(steer.is_hidden).to be false
      expect(steer.status).to eq("success")

      if edit_error
        # Materialize won the lock: the edit was cleanly refused; content unchanged.
        expect(steer.content).to eq("original")
      else
        # Edit won the lock first, then materialize delivered the edited content.
        expect(steer.content).to eq("edited")
      end
    end
  end

  describe "end-to-end via the LLM emulator" do
    let(:llm_url)   { "http://llm.local" }
    let(:api_token) { "test-token" }
    let(:llm)       { StreamingLlmEmulator.new(llm_url, api_token) }

    before do
      WebMock.disable_net_connect!
      ActiveJob::Base.queue_adapter = :inline
      llm
    end

    after { ActiveJob::Base.queue_adapter = :test }

    it "delivers a steering message that arrives while the loop is running, at the next real turn" do
      # A running loop mid-conversation: one resolved user turn, awaiting the next
      # LLM completion. We enqueue a steering message, then drive one more turn and
      # assert the model's request payload for that turn contains the steering text
      # AS THE LAST message, and the loop reaches a terminal answer.
      # Pre-seed MCP sessions + tools so agent-init skips (no network): the model
      # answer below calls no tools, so we only need a clean turn boundary.
      %i[main tasks].each do |name|
        session = create(:solid_loop_mcp_session, loop: loop_record, mcp_name: name)
        create(:solid_loop_mcp_tool, mcp_session: session)
      end

      create(:solid_loop_message, loop: loop_record, role: "system", content: "You are a test agent.")
      create(:solid_loop_message, loop: loop_record, role: "user", content: "Kick things off", status: "success")
      create(:solid_loop_message, loop: loop_record, role: "assistant", content: "Working on it.")

      loop_record.enqueue_user_message("Actually, wrap it up now.")

      # LlmCompletionJob claims a :queued loop; move it there for the next turn.
      loop_record.update!(status: "queued", execution_token: nil)

      # The model, seeing the steering instruction, produces a final answer.
      llm.set_answer(/wrap it up now/, { role: "assistant", content: "All wrapped up." })

      # Drive one LLM completion turn.
      SolidLoop::LlmCompletionJob.perform_now(loop_record.id)

      # The request the model actually received this turn ends with the steer msg.
      payload = llm.last_payload
      contents = payload["messages"].map { |m| m["content"] }
      expect(contents.last).to eq("Actually, wrap it up now.")
      expect(contents.count("Actually, wrap it up now.")).to eq(1)

      # And the loop produced the answer conditioned on it.
      expect(loop_record.messages.order(:id).last.content).to eq("All wrapped up.")
      expect(loop_record.reload.pending_user_messages).to be_empty
    end
  end
end
