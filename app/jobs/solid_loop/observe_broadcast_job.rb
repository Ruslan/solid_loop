module SolidLoop
  class ObserveBroadcastJob < ApplicationJob
    def perform(message_id)
      message = SolidLoop::Message.find_by(id: message_id)
      return unless message

      Turbo::StreamsChannel.broadcast_append_to(
        "solid_loop:loop:#{message.loop_id}",
        target: "sl-messages",
        partial: "solid_loop/messages/message",
        locals: { message: message }
      )
    end
  end
end
