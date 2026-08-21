require "rails_helper"

RSpec.describe SolidLoop::Janitor do
  let(:now) { Time.current }

  around do |example|
    original = [ SolidLoop.config.event_retention,
                 SolidLoop.config.mcp_inbound_session_retention,
                 SolidLoop.config.janitor_batch_size ]
    example.run
    SolidLoop.config.event_retention               = original[0]
    SolidLoop.config.mcp_inbound_session_retention = original[1]
    SolidLoop.config.janitor_batch_size            = original[2]
  end

  def event_at(time, eventable:)
    create(:solid_loop_event, eventable: eventable).tap do |e|
      e.update_columns(created_at: time)
    end
  end

  describe "with no retention configured" do
    it "is a no-op, because unbounded growth is the status quo an upgrade must not change" do
      loop_record = create(:solid_loop_loop)
      event_at(now - 10.years, eventable: loop_record)

      result = described_class.new(now: now).call

      expect(result.total).to eq(0)
      expect(SolidLoop::Event.count).to eq(1)
    end
  end

  describe "event_retention" do
    let!(:loop_record) { create(:solid_loop_loop) }

    it "deletes events older than the window and keeps the rest" do
      old     = event_at(now - 91.days, eventable: loop_record)
      edge    = event_at(now - 89.days, eventable: loop_record)
      current = event_at(now - 1.hour,  eventable: loop_record)

      SolidLoop.config.event_retention = 90.days
      result = described_class.new(now: now).call

      expect(result.events_deleted).to eq(1)
      expect(SolidLoop::Event.pluck(:id)).to contain_exactly(edge.id, current.id)
      expect { old.reload }.to raise_error(ActiveRecord::RecordNotFound)
    end

    it "clears a backlog larger than one batch" do
      5.times { event_at(now - 1.year, eventable: loop_record) }

      SolidLoop.config.event_retention    = 1.day
      SolidLoop.config.janitor_batch_size = 2
      result = described_class.new(now: now).call

      expect(result.events_deleted).to eq(5)
      expect(SolidLoop::Event.count).to eq(0)
    end

    it "is idempotent" do
      event_at(now - 1.year, eventable: loop_record)
      SolidLoop.config.event_retention = 1.day

      described_class.new(now: now).call
      expect(described_class.new(now: now).call.total).to eq(0)
    end
  end

  describe "mcp_inbound_session_retention" do
    it "deletes aged sessions together with the events that point at them" do
      old = create(:solid_loop_mcp_inbound_session)
      old.update_columns(created_at: now - 40.days)
      fresh = create(:solid_loop_mcp_inbound_session)

      old_event   = event_at(now - 40.days, eventable: old)
      fresh_event = event_at(now - 1.hour,  eventable: fresh)

      SolidLoop.config.mcp_inbound_session_retention = 30.days
      result = described_class.new(now: now).call

      expect(result.inbound_sessions_deleted).to eq(1)
      expect(SolidLoop::McpInboundSession.pluck(:id)).to eq([ fresh.id ])
      # No orphan left behind, even though event_retention is not configured.
      expect(SolidLoop::Event.pluck(:id)).to eq([ fresh_event.id ])
      expect { old_event.reload }.to raise_error(ActiveRecord::RecordNotFound)
    end

    it "prunes a session that was never terminated, not just closed ones" do
      stale = create(:solid_loop_mcp_inbound_session, terminated_at: nil)
      stale.update_columns(created_at: now - 40.days, last_used_at: now - 40.days)

      SolidLoop.config.mcp_inbound_session_retention = 30.days
      expect(described_class.new(now: now).call.inbound_sessions_deleted).to eq(1)
    end
  end

  describe "SolidLoop.prune!" do
    it "records the sweep for liveness monitoring" do
      SolidLoop.last_pruned_at = nil
      SolidLoop.prune!(now: now)

      expect(SolidLoop.last_pruned_at).to eq(now)
    end
  end
end
