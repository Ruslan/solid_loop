require "rails_helper"

# The LLM path of the durable lease + reaper design
# (docs/decisions/durable_attempt_lease.md): case 1/3/4 of
# the reaper, the born-hidden streaming shell, the reconciliation wrapper, and
# the steering-drain txn. The per-tool_call lease + tool reclaim (case 2) is
# covered elsewhere and is explicitly NOT exercised here.
#
# Hard-kill technique: LeaseCrashAgent injects a failpoint middleware that raises
# SimulatedHardCrash (< Exception, NOT StandardError), so no DB reconciliation
# runs — exactly like a real process kill. The spec then rewinds
# lease_expires_at into the past and runs the REAL SolidLoop.reap!.
RSpec.describe "Durable lease + reaper (LLM path)", type: :integration do
  let(:llm_url)   { "http://llm.local" }
  let(:api_token) { "test-token" }
  let(:llm)       { StreamingLlmEmulator.new(llm_url, api_token) }

  before do
    WebMock.disable_net_connect!
    ActiveJob::Base.queue_adapter = :test
    llm
  end

  after { clear_enqueued_jobs }

  include ActiveJob::TestHelper

  # Build a queued loop wired to LeaseCrashAgent, with a system + user message so
  # MessageBuilding assembles a real turn against the LLM emulator.
  def build_loop(crash_at: nil, streaming: true)
    loop_record = create(
      :solid_loop_loop,
      status: "queued",
      agent_class_name: "LeaseCrashAgent",
      state: { "crash_at" => crash_at, "streaming" => streaming, "base_url" => llm_url, "api_token" => api_token, "model" => "test-model" }.compact
    )
    create(:solid_loop_message, loop: loop_record, role: "system", content: "You are a test agent.", status: "success")
    create(:solid_loop_message, loop: loop_record, role: "user", content: "Do the task", status: "success")
    loop_record
  end

  def run_job(loop_id)
    SolidLoop::LlmCompletionJob.new.perform(loop_id)
  end

  def expire_lease!(loop_record)
    loop_record.update_column(:lease_expires_at, 1.hour.ago)
  end

  # -- lease derivation -------------------------------------------------------

  describe "lease derivation" do
    it "stamps a lease that strictly outlives the client read_timeout on claim (g)" do
      llm.set_answer(/Do the task/, { role: "assistant", content: "done" })
      loop_record = build_loop

      # Claim only: stop before the network by inspecting after a crash-at-claim run.
      crashy = build_loop(crash_at: "after_claim")
      expect { run_job(crashy.id) }.to raise_error(LeaseCrashAgent::SimulatedHardCrash)

      crashy.reload
      expect(crashy.status).to eq("running")
      expect(crashy.lease_expires_at).to be_present

      # read_timeout defaults to 600 (TestAgent#llm_provider has none) + 60 margin.
      expected_floor = Time.current + SolidLoop::LlmCompletionJob::READ_TIMEOUT
      expect(crashy.lease_expires_at).to be > expected_floor
    end

    it "a healthy in-flight (leased, unexpired) turn is NEVER reclaimed (g)" do
      loop_record = build_loop(crash_at: "after_claim")
      expect { run_job(loop_record.id) }.to raise_error(LeaseCrashAgent::SimulatedHardCrash)

      # Lease is far in the future (not expired). Reaper must not touch it.
      result = SolidLoop.reap!
      expect(result.total).to eq(0)
      expect(loop_record.reload.status).to eq("running")
      expect(enqueued_jobs).to be_empty
    end
  end

  # -- case 1: dead LLM turn --------------------------------------------------

  describe "reaper case 1 — expired lease (dead LLM turn)" do
    it "kill after claim → reaper requeues, no permanent running, one canonical message after retry (a)" do
      llm.set_answer(/Do the task/, { role: "assistant", content: "the final answer" })

      loop_record = build_loop(crash_at: "after_claim")
      expect { run_job(loop_record.id) }.to raise_error(LeaseCrashAgent::SimulatedHardCrash)
      expect(loop_record.reload.status).to eq("running")

      expire_lease!(loop_record)
      result = SolidLoop.reap!
      expect(result.requeued_dead_llm).to eq(1)

      loop_record.reload
      expect(loop_record.status).to eq("queued")
      expect(loop_record.execution_token).to be_nil
      expect(loop_record.lease_expires_at).to be_nil
      expect(SolidLoop::LlmCompletionJob).to have_been_enqueued.with(loop_record.id)

      # Retry the requeued turn against a NON-crashing agent (kill was transient).
      loop_record.update!(agent_class_name: "LeaseTestAgent")
      perform_enqueued_jobs

      loop_record.reload
      expect(loop_record.status).to eq("completed")
      canonical = loop_record.messages.where(role: "assistant", is_hidden: false, status: "success")
      expect(canonical.count).to eq(1)
      expect(canonical.first.content).to eq("the final answer")
    end

    it "kill mid-stream → shell failed+hidden, absent from retry payload, TWO provider HTTP calls (b)" do
      llm.set_answer(/Do the task/, { role: "assistant", content: "streamed-partial-then-final" })

      loop_record = build_loop(crash_at: "mid_stream", streaming: true)
      expect { run_job(loop_record.id) }.to raise_error(LeaseCrashAgent::SimulatedHardCrash)

      # The born-hidden processing shell exists but is hidden; the crash left it.
      shell = loop_record.messages.where(role: "assistant").order(:id).last
      expect(shell.status).to eq("processing")
      expect(shell.is_hidden).to be true

      expire_lease!(loop_record)
      SolidLoop.reap!

      shell.reload
      expect(shell.status).to eq("failed")
      expect(shell.is_hidden).to be true

      # Retry against a clean agent — a second provider call must occur (the
      # documented at-least-once boundary), and the retry payload must NOT carry
      # the failed partial shell (MessageBuilding filters is_hidden: false).
      loop_record.update!(agent_class_name: "LeaseTestAgent")
      # New answer keyed to the SAME user content (payload rebuilt from history).
      llm.set_answer(/Do the task/, { role: "assistant", content: "final canonical answer" })
      perform_enqueued_jobs

      expect(llm.requests.size).to eq(2)
      retry_payload = llm.requests.last
      partial_present = retry_payload["messages"].any? { |m| m["content"].to_s.include?("streamed-partial") }
      expect(partial_present).to be false

      loop_record.reload
      canonical = loop_record.messages.where(role: "assistant", is_hidden: false, status: "success")
      expect(canonical.count).to eq(1)
      expect(canonical.first.content).to eq("final canonical answer")
    end

    it "cleans an orphaned shell but does NOT requeue a paused/frozen loop" do
      loop_record = build_loop(crash_at: "mid_stream", streaming: true)
      expect { run_job(loop_record.id) }.to raise_error(LeaseCrashAgent::SimulatedHardCrash)

      # Freeze (admin) the loop while it is running+leased.
      loop_record.update_column(:frozen_at, Time.current)
      expire_lease!(loop_record)

      result = SolidLoop.reap!
      expect(result.cleaned_shell_loops).to eq(1)
      expect(result.requeued_dead_llm).to eq(0)

      loop_record.reload
      expect(loop_record.status).to eq("running") # frozen: status untouched
      expect(loop_record.lease_expires_at).to be_nil # stale lease cleared
      shell = loop_record.messages.where(role: "assistant").order(:id).last
      expect(shell.status).to eq("failed")
      expect(shell.is_hidden).to be true
      expect(SolidLoop::LlmCompletionJob).not_to have_been_enqueued
    end
  end

  # -- idempotency ------------------------------------------------------------

  it "redelivery of a committed turn no-ops (c)" do
    llm.set_answer(/Do the task/, { role: "assistant", content: "committed" })
    loop_record = build_loop # no crash

    perform_and_run = -> { run_job(loop_record.id) }
    perform_and_run.call
    expect(loop_record.reload.status).to eq("completed")

    # A duplicate job delivery must find the loop already terminal and no-op:
    # zero new HTTP calls, zero new messages.
    before_msgs = loop_record.messages.count
    before_requests = llm.requests.size
    perform_and_run.call
    expect(llm.requests.size).to eq(before_requests)
    expect(loop_record.messages.count).to eq(before_msgs)
    expect(loop_record.reload.status).to eq("completed")
  end

  # -- reconciliation wrapper --------------------------------------------------

  describe "reconciliation wrapper" do
    it "renamed/missing agent class fails the loop visibly; token + lease cleared (d)" do
      loop_record = build_loop
      # Claim happens, then the agent method blows up. Simulate a bug by pointing
      # at an agent whose llm_provider raises after claim: use a broken subclass.
      loop_record.update!(agent_class_name: "LeaseBrokenAgent")

      expect { run_job(loop_record.id) }.not_to raise_error

      loop_record.reload
      expect(loop_record.status).to eq("failed")
      expect(loop_record.execution_token).to be_nil
      expect(loop_record.lease_expires_at).to be_nil
      expect(loop_record.error_message).to match(/NoMethodError|NameError|RuntimeError/)
    end

    it "a genuinely missing agent class fails the still-queued loop, does not loop forever (d)" do
      loop_record = build_loop
      loop_record.update!(agent_class_name: "NoSuchAgentClassAtAll")

      expect { run_job(loop_record.id) }.not_to raise_error

      loop_record.reload
      expect(loop_record.status).to eq("failed")
      expect(loop_record.execution_token).to be_nil
      expect(loop_record.lease_expires_at).to be_nil
      expect(loop_record.error_message).to match(/NameError|uninitialized constant/)
      # Never claimed → no provider call made.
      expect(llm.requests).to be_empty
    end
  end

  # -- pause mid-stream fences a late commit (e) ------------------------------

  it "pause mid-stream fences a late commit; resume is clean (e)" do
    llm.set_answer(/Do the task/, { role: "assistant", content: "answer after resume" })

    loop_record = build_loop(crash_at: "mid_stream", streaming: true)
    expect { run_job(loop_record.id) }.to raise_error(LeaseCrashAgent::SimulatedHardCrash)

    # A concurrent pause rotates the token away and clears the lease.
    loop_record.agent.pause!
    loop_record.reload
    expect(loop_record.status).to eq("paused")
    expect(loop_record.execution_token).to be_nil
    expect(loop_record.lease_expires_at).to be_nil

    # Resume (clean agent) → queued → LLM turn → completed with a single canonical.
    # Re-register the answer: the crashed turn already consumed the first one (the
    # mid_stream crash fires AFTER the provider call), and the emulator serves
    # each scripted answer once.
    llm.set_answer(/Do the task/, { role: "assistant", content: "answer after resume" })
    loop_record.update!(agent_class_name: "LeaseTestAgent")
    loop_record.agent.resume!
    perform_enqueued_jobs

    loop_record.reload
    expect(loop_record.status).to eq("completed")
    canonical = loop_record.messages.where(role: "assistant", is_hidden: false, status: "success")
    expect(canonical.count).to eq(1)
  end

  # -- case 3: dropped-enqueue gap repair -------------------------------------

  describe "reaper case 3 — dropped enqueue (lease NULL, zero unresolved tools)" do
    it "repairs a running loop stuck with lease NULL and nothing to resolve (i)" do
      loop_record = create(:solid_loop_loop, status: "running", agent_class_name: "LeaseTestAgent", execution_token: "tok")
      loop_record.update_column(:lease_expires_at, nil)
      create(:solid_loop_message, loop: loop_record, role: "user", content: "hi", status: "success")

      result = SolidLoop.reap!
      expect(result.repaired_gaps).to eq(1)

      loop_record.reload
      expect(loop_record.status).to eq("queued")
      expect(loop_record.execution_token).to be_nil
      expect(SolidLoop::LlmCompletionJob).to have_been_enqueued.with(loop_record.id)
    end

    it "case 3 does NOT fire on a tool-phase loop with unresolved tool calls (partition with case 2)" do
      # Case 2 and case 3 partition tool-phase loops: unresolved tools ⇒ case 2
      # territory; zero unresolved ⇒ case 3 gap-repair. Here the tool_call carries
      # a LIVE lease, so case 2 (respects live leases) ALSO leaves it alone —
      # isolating the assertion that case 3 never repairs a loop with unresolved
      # tools.
      loop_record = create(:solid_loop_loop, status: "running", agent_class_name: "LeaseTestAgent", execution_token: "tok")
      loop_record.update_column(:lease_expires_at, nil)
      create(:solid_loop_message, loop: loop_record, role: "user", content: "hi", status: "success")
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "calling", status: "success")
      create(:solid_loop_tool_call, message: assistant, function_name: "list_files", tool_call_id: "call_x",
                                    lease_token: SecureRandom.uuid, leased_until: 1.hour.from_now)

      result = SolidLoop.reap!
      expect(result.repaired_gaps).to eq(0)         # case 3 inert
      expect(result.requeued_stalled_tools).to eq(0) # case 2 respects the live lease

      loop_record.reload
      expect(loop_record.status).to eq("running") # tool phase left alone
      expect(loop_record.execution_token).to eq("tok")
      expect(enqueued_jobs).to be_empty
    end
  end

  # -- case 4: lost queue row -------------------------------------------------

  describe "reaper case 4 — stale queued row" do
    it "re-enqueues a loop queued longer than the threshold" do
      loop_record = create(:solid_loop_loop, status: "queued", agent_class_name: "LeaseTestAgent")
      loop_record.update_column(:updated_at, (SolidLoop.config.queued_reap_threshold + 60).seconds.ago)

      result = SolidLoop.reap!
      expect(result.requeued_stale_queue).to eq(1)
      expect(SolidLoop::LlmCompletionJob).to have_been_enqueued.with(loop_record.id)
    end

    it "leaves a freshly-queued loop alone" do
      loop_record = create(:solid_loop_loop, status: "queued", agent_class_name: "LeaseTestAgent")

      result = SolidLoop.reap!
      expect(result.requeued_stale_queue).to eq(0)
      expect(enqueued_jobs).to be_empty
    end
  end

  # -- health signal ----------------------------------------------------------

  it "records the timestamp of the last successful reap (health signal)" do
    SolidLoop.last_reaped_at = nil
    freeze = Time.current
    SolidLoop.reap!(now: freeze)
    expect(SolidLoop.last_reaped_at).to eq(freeze)
  end

  # -- steering delivered exactly once across a reaper-retried turn (h) --------

  it "delivers steering exactly once across a reaper-retried turn (h)" do
    loop_record = build_loop(crash_at: "after_claim")

    # Enqueue steering onto the (running, leased) loop after the claim crash.
    expect { run_job(loop_record.id) }.to raise_error(LeaseCrashAgent::SimulatedHardCrash)
    steer = loop_record.enqueue_user_message("also check config.yml")
    expect(loop_record.pending_user_messages.count).to eq(1)

    # Reaper requeues the dead turn.
    expire_lease!(loop_record)
    SolidLoop.reap!

    # Retry against a clean agent; the drain delivers the steering exactly once.
    loop_record.update!(agent_class_name: "LeaseTestAgent")
    llm.set_answer(/config\.yml/, { role: "assistant", content: "checked config" })
    llm.set_answer(/Do the task/, { role: "assistant", content: "checked config" })
    perform_enqueued_jobs

    steer.reload
    expect(steer.status).to eq("success")
    expect(steer.is_hidden).to be false
    delivered = loop_record.messages.where(steering: true, status: "success")
    expect(delivered.count).to eq(1)
  end
end
