# This migration comes from solid_loop (originally 20260714000100)
class SolidLoopAddMessageSteering < ActiveRecord::Migration[7.1]
  def change
    # Marks a user message that was enqueued as a "steering" instruction onto a
    # live loop: staged (hidden) and editable/cancellable while `status: pending`,
    # then materialized into the conversation (un-hidden, `status: success`) at the
    # next turn boundary. The flag lets the host app surface still-pending steering
    # messages distinctly from ordinary conversation and from permanently-hidden
    # rows (e.g. compaction notes).
    add_column :solid_loop_messages, :steering, :boolean, default: false, null: false

    # Partial index to make "the loop's still-pending steering messages" cheap.
    add_index :solid_loop_messages,
      [ :loop_id, :id ],
      where: "steering AND status = 'pending'",
      name: "index_solid_loop_messages_on_pending_steering"
  end
end
