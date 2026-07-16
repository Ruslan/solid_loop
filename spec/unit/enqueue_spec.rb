require "rails_helper"

RSpec.describe "SolidLoop.enqueue!" do
  include ActiveJob::TestHelper

  around do |example|
    old = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    example.run
    ActiveJob::Base.queue_adapter = old
  end

  it "enqueues the job exactly once and returns the enqueued job" do
    job = nil
    expect {
      job = SolidLoop.enqueue!(SolidLoop::LlmCompletionJob, 42)
    }.to have_enqueued_job(SolidLoop::LlmCompletionJob).with(42).exactly(:once)

    expect(job).to be_a(SolidLoop::LlmCompletionJob)
    expect(job).to be_successfully_enqueued
    expect(job.arguments).to eq([ 42 ])
  end

  it "raises EnqueueError when a before_enqueue callback aborts the enqueue" do
    abort_cb = -> { throw :abort }
    SolidLoop::LlmCompletionJob.set_callback(:enqueue, :before, abort_cb)

    begin
      expect {
        SolidLoop.enqueue!(SolidLoop::LlmCompletionJob, 42)
      }.to raise_error(SolidLoop::EnqueueError, /LlmCompletionJob/)
      expect(enqueued_jobs).to be_empty
    ensure
      # Remove ONLY the temporary callback (not any legitimate enqueue callbacks).
      SolidLoop::LlmCompletionJob.skip_callback(:enqueue, :before, abort_cb)
    end
  end

  it "rolls back the enclosing DB transaction when the enqueue aborts" do
    loop_record = create(:solid_loop_loop, status: "init")
    abort_cb = -> { throw :abort }
    SolidLoop::LlmCompletionJob.set_callback(:enqueue, :before, abort_cb)

    begin
      expect {
        loop_record.transaction do
          loop_record.update!(status: "queued")
          SolidLoop.enqueue!(SolidLoop::LlmCompletionJob, loop_record.id)
        end
      }.to raise_error(SolidLoop::EnqueueError)
    ensure
      SolidLoop::LlmCompletionJob.skip_callback(:enqueue, :before, abort_cb)
    end

    # The state change committed with no successor job would strand the loop;
    # instead the abort rolls it back.
    expect(loop_record.reload.status).to eq("init")
  end
end
