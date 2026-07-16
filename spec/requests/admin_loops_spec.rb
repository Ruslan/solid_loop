require "rails_helper"

RSpec.describe "SolidLoop admin loops actions", type: :request do
  let(:loop_record) { create(:solid_loop_loop, status: "running") }
  let(:show_path) { "/solid_loop/loops/#{loop_record.id}" }

  describe "PATCH observe" do
    it "toggles observe mode on and redirects with a notice" do
      expect(loop_record.observe_enabled).to be_falsey

      patch "/solid_loop/loops/#{loop_record.id}/observe"

      expect(response).to redirect_to(show_path)
      expect(flash[:notice]).to eq("Observe mode toggled.")
      expect(loop_record.reload.observe_enabled).to be(true)
    end

    it "toggles observe mode back off" do
      loop_record.update!(observe_enabled: true)
      patch "/solid_loop/loops/#{loop_record.id}/observe"
      expect(loop_record.reload.observe_enabled).to be(false)
    end
  end

  describe "PATCH freeze" do
    it "pauses the loop and stamps frozen_at" do
      patch "/solid_loop/loops/#{loop_record.id}/freeze"

      expect(response).to redirect_to(show_path)
      expect(flash[:notice]).to eq("Loop frozen.")
      loop_record.reload
      expect(loop_record.status).to eq("paused")
      expect(loop_record.frozen_at).to be_present
      expect(loop_record.admin_frozen?).to be(true)
    end
  end

  describe "PATCH unfreeze" do
    it "clears frozen_at" do
      loop_record.update!(status: "paused", frozen_at: Time.current)

      patch "/solid_loop/loops/#{loop_record.id}/unfreeze"

      expect(response).to redirect_to(show_path)
      expect(flash[:notice]).to eq("Loop unfrozen.")
      expect(loop_record.reload.frozen_at).to be_nil
    end
  end

  describe "PATCH force_stop" do
    it "fails the loop with an admin error message and an alert" do
      patch "/solid_loop/loops/#{loop_record.id}/force_stop"

      expect(response).to redirect_to(show_path)
      expect(flash[:alert]).to eq("Loop force stopped.")
      loop_record.reload
      expect(loop_record.status).to eq("failed")
      expect(loop_record.error_message).to eq("Stopped by admin UI")
    end

    it "clears the execution token AND the lease so the reaper can never re-select it" do
      loop_record.update!(execution_token: "tok", lease_expires_at: 1.minute.from_now)

      patch "/solid_loop/loops/#{loop_record.id}/force_stop"

      loop_record.reload
      expect(loop_record.status).to eq("failed")
      expect(loop_record.execution_token).to be_nil
      expect(loop_record.lease_expires_at).to be_nil
    end
  end
end
