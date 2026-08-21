module SolidLoop
  class ToolCall < ApplicationRecord
    # `touch: true`: a tool_call's OUTCOME (result / is_success / executed_at)
    # fills in via a nested write LONG after its parent assistant message was
    # created. Touching the message on every tool_call write bumps the message's
    # `updated_at`, so a host polling messages by `updated_at > cursor` re-syncs
    # the enriched tool_call even once that message is no longer the newest —
    # otherwise the outcome (e.g. a rejection) can stay stuck client-side.
    belongs_to :message, inverse_of: :tool_calls, touch: true
    belongs_to :mcp_session, class_name: "SolidLoop::McpSession", optional: true, inverse_of: :tool_calls

    scope :ordered, -> { order(:id) }

    # Stable per-invocation idempotency key. `executed_at` prevents SolidLoop
    # from re-invoking a checkpointed tool, but a crash between a remote side
    # effect and the checkpoint commit can still double-invoke: handlers of
    # irreversible tools should dedupe on this key (delivered via
    # `CallContext#idempotency_key` in-process and MCP `_meta` on the wire).
    def idempotency_key
      "solid_loop:tool_call:#{id}"
    end

    # The per-tool_call lease (docs/decisions/durable_attempt_lease.md).
    # A live lease means THIS worker's `lease_token` is stamped and the lease has
    # not expired. The canonical completion write re-checks this under the row
    # lock (alongside the loop's execution_token) so a stale worker whose lease
    # was revoked by pause/reclaim writes nothing canonical.
    #
    # `now` is passed explicitly so a single fenced transaction evaluates expiry
    # against one consistent clock.
    def lease_held_by?(token, now: Time.current)
      token.present? &&
        lease_token == token &&
        leased_until.present? &&
        leased_until > now
    end

    def response_message
      message.loop.messages
        .where(role: :tool, tool_call_id: tool_call_id)
        .where("id > ?", message_id)
        .order(:id)
        .first
    end

    after_commit { message.broadcast_update }
  end
end
