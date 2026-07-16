require "rails_helper"

# Two reapers racing one expired lease must resolve to EXACTLY ONE acting
# (case 1 re-checks the expiry under the row lock). Real threads on distinct
# Postgres backends so `with_lock` genuinely contends — asserted via distinct
# pg_backend_pid().
RSpec.describe "Reaper concurrency", type: :integration do
  # Opt out of transactional fixtures at CLASS scope so the two threads land on
  # distinct Postgres backends (a before(:each) flip is too late — Rails opens
  # the fixture transaction in before_setup).
  self.use_transactional_tests = false

  after do
    SolidLoop::ToolCall.delete_all
    SolidLoop::Message.delete_all
    SolidLoop::Event.delete_all
    SolidLoop::Loop.delete_all
    clear_enqueued_jobs
  end

  include ActiveJob::TestHelper

  before { ActiveJob::Base.queue_adapter = :test }

  it "two reapers race one expired lease → exactly one acts (f)" do
    loop_record = create(
      :solid_loop_loop,
      status: "running",
      agent_class_name: "LeaseTestAgent",
      execution_token: "tok"
    )
    loop_record.update_column(:lease_expires_at, 1.hour.ago)

    backends = Concurrent::Array.new
    results  = Concurrent::Array.new
    barrier  = Concurrent::CyclicBarrier.new(2)

    threads = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          backends << conn.select_value("SELECT pg_backend_pid()")
          barrier.wait
          results << SolidLoop.reap!
        end
      end
    end
    threads.each(&:join)

    # Genuinely distinct backends (guards against a false-assurance test).
    expect(backends.uniq.size).to eq(2)

    # Exactly one reaper requeued the dead LLM turn.
    total_requeued = results.sum(&:requeued_dead_llm)
    expect(total_requeued).to eq(1)

    loop_record.reload
    expect(loop_record.status).to eq("queued")
    expect(loop_record.execution_token).to be_nil
    expect(loop_record.lease_expires_at).to be_nil
  end
end
