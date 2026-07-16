require "rails_helper"

RSpec.describe SolidLoop::ObserveBroadcastJob do
  # turbo-rails is an optional host-app dependency and is not loaded in the
  # dummy test app, so we stub the broadcast channel constant.
  let(:streams_channel) { class_double("Turbo::StreamsChannel").as_stubbed_const }

  it "does nothing when the message no longer exists" do
    expect { described_class.new.perform(-1) }.not_to raise_error
  end

  it "broadcasts an append of the message partial to the loop stream" do
    loop_record = create(:solid_loop_loop)
    message = create(:solid_loop_message, loop: loop_record, role: "assistant", content: "hello")

    expect(streams_channel).to receive(:broadcast_append_to).with(
      "solid_loop:loop:#{loop_record.id}",
      hash_including(
        target: "sl-messages",
        partial: "solid_loop/messages/message",
        locals: { message: message }
      )
    )

    described_class.new.perform(message.id)
  end
end
