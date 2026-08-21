module SolidLoop
  class Loop < ApplicationRecord
    belongs_to :subject, polymorphic: true, optional: true
    has_many :messages, class_name: "SolidLoop::Message", foreign_key: :loop_id, dependent: :destroy, inverse_of: :loop
    has_many :tool_calls, through: :messages, class_name: "SolidLoop::ToolCall"
    has_many :events, class_name: "SolidLoop::Event", foreign_key: :loop_id, dependent: :destroy, inverse_of: :loop
    has_many :mcp_sessions, class_name: "SolidLoop::McpSession", foreign_key: :loop_id, dependent: :destroy, inverse_of: :loop
    has_many :mcp_tools, through: :mcp_sessions

    def agent
      return nil unless agent_class_name.present?
      agent_class_name.constantize.new(self)
    end

    enum :status, {
      init: "init",
      queued: "queued",
      running: "running",
      paused: "paused",
      completed: "completed",
      failed: "failed"
    }, default: :init

    ACTIVE_STATUSES = %w[init queued running].freeze

    # Seconds this loop has actually WORKED: LLM generation plus tool execution.
    # Derived rather than stored so it can never drift from the counters that
    # feed it (`duration_generation` is incremented on both the success and the
    # failure path; `duration_tools` on each tool invocation).
    #
    # This is what `max_duration` budgets against. Wall clock since `created_at`
    # would also count time the loop spent paused, failed, or simply waiting in a
    # queue — so a loop resumed after an outage could exhaust its whole budget
    # having done none of the work, and a loop paused overnight would be dead on
    # arrival. Work that a hard kill lost is not counted either, which is the
    # right direction to err: you do not spend budget on work you did not get.
    def work_duration
      duration_generation.to_f + duration_tools.to_f
    end
    STOPPABLE_STATUSES = (ACTIVE_STATUSES + [ "paused" ]).freeze

    # Statuses `Base#resume!` will re-enter. `completed` is included on purpose:
    # continuing a finished conversation is a legitimate operation for a chat.
    # It is also the one that surprises callers who mean "restart what stalled" —
    # a resumed `completed` loop appends to a run that had already reported its
    # result — so `resume!` takes a `from:` to narrow this set.
    RESUMABLE_STATUSES = %w[init paused failed completed].freeze

    def admin_frozen?
      frozen_at.present?
    end

    # CAS on status (and optionally the generation token) under the row lock.
    # An optional block runs INSIDE the lock, after the checks pass and before
    # the status write: use it for generation-owned side writes (message
    # states, counters) so a losing CAS performs zero mutations.
    def transition_status(from:, to:, expected_execution_token: :any, **attributes)
      transitioned = false

      with_lock do
        next unless Array(from).map(&:to_s).include?(status)
        next if expected_execution_token != :any && execution_token != expected_execution_token

        yield if block_given?
        update!(**attributes, status: to)
        transitioned = true
      end

      transitioned
    end

    # Fence for generation-owned writes that keep the loop `running`: takes the
    # row lock, re-validates that the caller's generation still owns the loop,
    # and only then yields. Returns true when the block ran; on a stale token
    # (pause/stop/resume has moved the generation on) nothing is written.
    def with_generation(expected_execution_token)
      owned = false

      with_lock do
        next unless running? && execution_token == expected_execution_token

        yield
        owned = true
      end

      owned
    end

    # Unresolved tool calls of the CURRENT conversation tail only. Recovery
    # must never resurrect an obsolete tool turn, so selection starts from the
    # newest visible user/assistant message and proceeds only when that tail is
    # an assistant turn carrying tool calls.
    #
    # TODO(backlog): resolution matches tool response messages by the
    # `tool_call_id` string; a hard FK (+ unique index) from the tool response
    # Message to its ToolCall row would make this join-able and typo-proof.
    def unresolved_tool_calls
      tail = messages
        .where(is_hidden: false, role: %i[user assistant])
        .order(id: :desc)
        .first
      return SolidLoop::ToolCall.none unless tail&.assistant?

      response_ids = messages
        .where(role: :tool)
        .where("id > ?", tail.id)
        .pluck(:tool_call_id)

      tail.tool_calls.ordered.where.not(tool_call_id: response_ids)
    end



    # ---------------------------------------------------------------------------
    # Steering — enqueue a user message onto a live loop, delivered to the model
    # at the NEXT turn boundary.
    #
    # A steering message is STAGED: `role: user, steering: true, is_hidden: true,
    # status: pending`. Being hidden keeps it out of the in-flight turn's assembled
    # conversation (MessageBuilding filters `is_hidden: false`); being `steering`
    # + `pending` marks it as still-undelivered so the host app can show it as
    # "pending" and so edit/cancel are allowed. `MessageBuilding#build_messages`
    # materializes staged messages at the start of each turn (un-hide + mark
    # `status: success`), which appends them AFTER the last resolved exchange and
    # makes them immutable history. See `drain_pending_steering!`.
    #
    # Positioning: the live conversation orders by `COALESCE(conversation_order,
    # id)`. An `id` alone is NOT enough — a steering message's `id` is frozen at
    # ENQUEUE time, so a message enqueued mid-turn (after the assistant's
    # `tool_calls` row is written but before its `tool` result rows are) sorts
    # BETWEEN the assistant and its tool results, breaking the assistant/tool
    # pairing invariant. Instead, delivery (see `drain_pending_steering!`) allocates
    # a fresh, monotonic `conversation_order` value AT DELIVERY TIME, which sorts
    # after the whole already-resolved batch. Ordinary messages leave
    # `conversation_order` NULL and fall back to `id` unchanged.
    STEERABLE_STATUSES = %w[init queued running paused].freeze

    # Enqueue a free-text user message onto this loop. Returns the created
    # (staged) Message, or raises if the loop is terminal.
    def enqueue_user_message(content)
      with_lock do
        unless STEERABLE_STATUSES.include?(status)
          raise SteeringError, "cannot steer a #{status} loop"
        end

        messages.create!(
          role: "user",
          content: content,
          steering: true,
          is_hidden: true,
          status: "pending"
        )
      end
    end

    # Still-pending (staged, not-yet-delivered) steering messages, in enqueue order.
    def pending_user_messages
      messages.where(steering: true, status: "pending").order(:id)
    end

    # Edit a still-pending steering message's content. Rejected (raises) once the
    # message has been delivered (materialized) or was cancelled. The row lock +
    # status re-check fences against a concurrent materialize: whoever takes the
    # lock first wins; a message mid-/post-materialize reads `status != pending`
    # and the edit is refused.
    def edit_pending_message(message_id, content)
      message = messages.find(message_id)

      message.with_lock do
        unless message.steering? && message.pending?
          raise SteeringError, "message #{message_id} is no longer pending; cannot edit"
        end

        message.update!(content: content)
      end

      message
    end

    # Cancel (delete) a still-pending steering message so it is never delivered.
    # Rejected (raises) once delivered. Same fence as edit. Returns true.
    def cancel_pending_message(message_id)
      message = messages.find(message_id)

      message.with_lock do
        unless message.steering? && message.pending?
          raise SteeringError, "message #{message_id} is no longer pending; cannot cancel"
        end

        message.destroy!
      end

      true
    end

    # Materialize the loop's staged steering messages into the live conversation.
    # Called at the START of each turn's `build_messages` — a resolved boundary
    # (the previous turn's tool results are all written; no half-open batch is
    # created between here and assembly).
    #
    # Exactly-once / crash-safety: each message is flipped `pending -> success` and
    # un-hidden inside its own row lock, guarded by a `pending?` re-check. A retried
    # turn-build (or a second concurrent build) re-reads the row as `success` and
    # skips it — never re-materializing. A concurrent edit/cancel either won the
    # lock first (message stays pending, gets materialized next) or lost it (sees
    # `success` and is refused): no half-applied state.
    def drain_pending_steering!
      # One committed, row-locked transaction. Lock the pending
      # steering rows FOR UPDATE in ID order and materialize them, then COMMIT —
      # all before the caller assembles the payload, so assembly reads a settled
      # conversation. Locking-and-reloading in one query closes the pluck-then-
      # find gap: a row cancelled/deleted between selection and lock simply is
      # not returned by the locking SELECT (tolerated). A concurrent edit/cancel
      # either won its own row lock first (row stays pending → materialized next
      # turn) or blocks here and then reads `success` and is refused.
      transaction do
        pending = pending_user_messages.lock("FOR UPDATE").to_a
        pending.each do |message|
          # Re-check under the held lock (defensive; the WHERE already filters).
          next unless message.steering? && message.pending?

          # Allocate the ordering value HERE, at delivery time — not the frozen
          # enqueue-time id — so the message sorts after every already-resolved
          # message written between enqueue and now (e.g. the tool results of a
          # batch the assistant opened mid-turn).
          message.update!(is_hidden: false, status: "success", conversation_order: next_conversation_order)
        end
      end
    end

    after_update_commit :broadcast_status_change, if: :saved_change_to_status?

    private

    # A fresh, monotonic ordering value drawn from the table's EXISTING primary-key
    # id sequence (no custom sequence — schema.rb / db:schema:load must stay clean).
    # nextval is atomic, monotonic and gap-tolerant; occasionally consuming an id
    # number is harmless.
    def next_conversation_order
      self.class.connection.select_value("SELECT nextval(pg_get_serial_sequence('solid_loop_messages', 'id'))")
    end

    def broadcast_status_change
      ActiveSupport::Notifications.instrument("solid_loop.loop_status_changed", loop: self)
    end
  end
end
