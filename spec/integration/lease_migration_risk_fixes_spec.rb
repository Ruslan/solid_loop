require "rails_helper"

# Migration-safety contracts (docs/decisions/durable_attempt_lease.md):
#   - Atomic nullity of the tool lease pair (DB CHECK).
#   - `default_read_timeout` as the single coherent source for the Native
#     adapter's HTTP fallback (so the derived lease and the actual client timeout
#     can't diverge).
#   - `Reaper::Result#cleaned_shell_loops` (named to reflect that it is a per-loop
#     count, not a shell-row count).
RSpec.describe "Durable lease — migration-safety contracts", type: :integration do
  describe "tool lease pair atomic nullity (DB CHECK)" do
    # A tool_call whose lease pair is half-set (token present, leased_until NULL)
    # is never reclaimable: `lease_token IS NULL OR leased_until < now` is false OR
    # NULL — never true. The CHECK forbids the half-set state entirely.
    def unresolved_tool_call
      loop_record = create(:solid_loop_loop, status: "running", execution_token: SecureRandom.uuid,
                                             agent_class_name: "LeaseTestAgent")
      loop_record.update_column(:lease_expires_at, nil)
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "c", status: "success")
      create(:solid_loop_tool_call, message: assistant, function_name: "t",
                                    tool_call_id: "call_0", arguments: {}, is_success: nil)
    end

    it "rejects a half-set lease pair (token set, leased_until NULL)" do
      tc = unresolved_tool_call
      expect {
        tc.update_columns(lease_token: SecureRandom.uuid, leased_until: nil) # bypass model, force raw invariant
      }.to raise_error(ActiveRecord::StatementInvalid, /tool_lease_pair_both_or_neither/)
    end

    it "rejects the other half-set direction (leased_until set, token NULL)" do
      tc = unresolved_tool_call
      expect {
        tc.update_columns(lease_token: nil, leased_until: 1.minute.from_now)
      }.to raise_error(ActiveRecord::StatementInvalid, /tool_lease_pair_both_or_neither/)
    end

    it "allows both-NULL (free) and both-set (leased) pairs" do
      tc = unresolved_tool_call
      expect { tc.update_columns(lease_token: nil, leased_until: nil) }.not_to raise_error
      expect {
        tc.update_columns(lease_token: SecureRandom.uuid, leased_until: 1.minute.from_now)
      }.not_to raise_error
    end
  end

  describe "Native falls back to config.default_read_timeout" do
    # The lease is derived from default_read_timeout; the Faraday client timeout
    # must be the SAME value when no explicit read_timeout is passed, or a healthy
    # turn could outlive its lease assumption (invariant lease > client timeout).
    it "uses SolidLoop.config.default_read_timeout when no read_timeout is given" do
      orig = SolidLoop.config.default_read_timeout
      begin
        SolidLoop.config.default_read_timeout = 123
        adapter = SolidLoop::Adapters::Native.new(
          base_url: "http://x", api_token: "t", payload: { messages: [] }
        )
        expect(adapter.instance_variable_get(:@read_timeout)).to eq(123)
      ensure
        SolidLoop.config.default_read_timeout = orig
      end
    end

    it "still honors an explicit read_timeout argument over the config fallback" do
      adapter = SolidLoop::Adapters::Native.new(
        base_url: "http://x", api_token: "t", payload: { messages: [] }, read_timeout: 42
      )
      expect(adapter.instance_variable_get(:@read_timeout)).to eq(42)
    end

    it "keeps the invariant lease > client timeout coherent under a reconfigured default" do
      orig = SolidLoop.config.default_read_timeout
      begin
        SolidLoop.config.default_read_timeout = 60 # the ADR's divergence example
        lease = SolidLoop.config.llm_lease_duration(Struct.new(:llm_provider).new({}))
        adapter = SolidLoop::Adapters::Native.new(
          base_url: "http://x", api_token: "t", payload: { messages: [] }
        )
        client_timeout = adapter.instance_variable_get(:@read_timeout)
        expect(client_timeout).to eq(60)
        expect(lease).to be > client_timeout # 60 + margin > 60 (no longer 600 vs 60)
      ensure
        SolidLoop.config.default_read_timeout = orig
      end
    end
  end

  describe "Reaper::Result#cleaned_shell_loops" do
    include ActiveJob::TestHelper
    before { ActiveJob::Base.queue_adapter = :test }
    after { clear_enqueued_jobs }

    it "counts LOOPS whose orphaned processing shells were cleaned (per-loop)" do
      loop_record = create(:solid_loop_loop, status: "failed", agent_class_name: "LeaseTestAgent")
      # Two orphaned shells on ONE loop → the per-loop counter increments by 1.
      2.times do
        create(:solid_loop_message, loop: loop_record, role: "assistant", status: "processing",
                                    content: "partial", is_hidden: true)
      end

      result = SolidLoop.reap!
      expect(result).to respond_to(:cleaned_shell_loops)
      expect(result.cleaned_shell_loops).to eq(1) # one LOOP, though two shell rows were cleaned
      expect(loop_record.messages.where(role: "assistant", status: "processing").count).to eq(0)
      expect(result.total).to be >= 1
    end
  end
end
