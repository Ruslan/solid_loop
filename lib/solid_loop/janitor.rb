# frozen_string_literal: true

module SolidLoop
  # Age-based retention for the two tables that grow without bound: wire-log
  # Events (one per LLM turn, per tool call and per inbound MCP request) and the
  # McpInboundSessions issued to external clients.
  #
  # Nothing here is on by default — an operator opts in per table, because "how
  # long must the audit trail survive" is a business answer, not a gem's:
  #
  #   SolidLoop.configure do |c|
  #     c.event_retention                = 90.days
  #     c.mcp_inbound_session_retention  = 30.days
  #   end
  #
  # Deletes in batches (`janitor_batch_size`) so a sweep never takes one long
  # lock on a hot, append-only table. Idempotent and safe to run concurrently:
  # two janitors racing on the same batch both issue `delete_all` and the loser
  # simply deletes zero rows.
  #
  # Rows are removed with `delete_all` — no callbacks, no instantiation. That is
  # deliberate for volume, and the only ActiveRecord callback in play would be
  # `McpInboundSession`'s `dependent: :destroy`, which this replaces explicitly
  # by deleting a doomed session's events first (see `prune_inbound_sessions!`).
  #
  # NOTE: the first sweep after enabling retention on an existing install may
  # have years of backlog to clear and can run long. Either let the recurring
  # job chip away at it, or do the initial bulk delete out of band.
  class Janitor
    Result = Struct.new(:events_deleted, :inbound_sessions_deleted, keyword_init: true) do
      def total = events_deleted + inbound_sessions_deleted
    end

    def initialize(now: Time.current)
      @now    = now
      @config = SolidLoop.config
    end

    def call
      result = Result.new(
        events_deleted:           prune_events!,
        inbound_sessions_deleted: prune_inbound_sessions!
      )
      SolidLoop.last_pruned_at = @now
      log(result)
      result
    end

    private

    def prune_events!
      retention = @config.event_retention
      return 0 unless retention

      delete_in_batches(SolidLoop::Event.where(created_at: ...(@now - retention)))
    end

    # Sessions are pruned by CREATION age, not by `last_used_at` or
    # `terminated_at`: a client that never terminates and never returns would
    # otherwise pin its row forever, which is precisely the leak being closed.
    #
    # A session's events are deleted first. They may still exist even after
    # `prune_events!` — the two retentions are independent, and a shorter session
    # retention would otherwise strand events pointing at a deleted session.
    def prune_inbound_sessions!
      retention = @config.mcp_inbound_session_retention
      return 0 unless retention

      scope   = SolidLoop::McpInboundSession.where(created_at: ...(@now - retention))
      deleted = 0

      loop do
        ids = scope.limit(batch_size).pluck(:id)
        break if ids.empty?

        SolidLoop::Event
          .where(eventable_type: "SolidLoop::McpInboundSession", eventable_id: ids)
          .delete_all
        deleted += SolidLoop::McpInboundSession.where(id: ids).delete_all
      end

      deleted
    end

    def delete_in_batches(scope)
      deleted = 0
      loop do
        ids = scope.limit(batch_size).pluck(:id)
        break if ids.empty?

        deleted += scope.model.where(id: ids).delete_all
      end
      deleted
    end

    def batch_size
      @config.janitor_batch_size
    end

    def log(result)
      return unless defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger
      return if result.total.zero?

      Rails.logger.info(
        "SolidLoop::Janitor pruned #{result.events_deleted} event(s) and " \
        "#{result.inbound_sessions_deleted} inbound session(s)"
      )
    end
  end
end
