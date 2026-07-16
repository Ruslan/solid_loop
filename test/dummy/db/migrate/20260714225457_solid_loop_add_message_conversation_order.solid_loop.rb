# This migration comes from solid_loop (originally 20260714000200)
class SolidLoopAddMessageConversationOrder < ActiveRecord::Migration[7.1]
  def change
    # Explicit conversation position for a message, decoupled from its primary-key
    # `id`. NULL for ordinary messages (they order by `id` as before); populated
    # only for DELIVERED steering messages, where `id` (frozen at enqueue time) can
    # fall between a half-open assistant(tool_calls) batch and its tool results. The
    # live conversation orders by `COALESCE(conversation_order, id)`, and delivery
    # allocates a fresh, monotonic value so a steering message always sorts after
    # the whole resolved batch. See Loop#drain_pending_steering!.
    add_column :solid_loop_messages, :conversation_order, :bigint

    add_index :solid_loop_messages, [ :loop_id, :conversation_order ]
  end
end
