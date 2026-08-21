require "solid_loop/version"
require "solid_loop/engine"
require "solid_loop/mcp_client"
require "solid_loop/configuration"
require "solid_loop/redaction"
require "solid_loop/lease_renewer"
require "solid_loop/lease_heartbeat"
require "solid_loop/reaper"
require "solid_loop/janitor"

module SolidLoop
  class CancellationError < StandardError; end
  class LimitExceededError < StandardError; end
  # Raised on the main LLM-turn path when the background lease heartbeat has
  # LOST the lease (a conditional renew touched 0 rows — the generation token
  # rotated away via pause/stop/reclaim, or the reaper already reclaimed the
  # turn). The main path must raise this BEFORE any canonical write so a worker
  # that no longer owns the loop never commits a turn. See LeaseHeartbeat.
  class LostLease < StandardError; end
  # Raised when a steering operation is invalid: enqueue on a terminal loop, or
  # edit/cancel of an already-delivered (or non-steering) message.
  class SteeringError < StandardError; end
  # Raised when a successor job could not be enqueued (ActiveJob `perform_later`
  # returned a non-`successfully_enqueued?` job — e.g. a `before_enqueue`
  # callback did `throw :abort`). Every dispatch site runs inside a DB
  # transaction, so raising here rolls back the enclosing state change instead
  # of committing it with no successor job to carry the loop forward.
  class EnqueueError < StandardError; end
  # Raised by `Base#resume!` when the loop is held by an admin freeze. A TYPED
  # error (not a bare StandardError with a magic string) so a host can tell an
  # expected user-facing case — "unfreeze it first", a 422 — apart from a real
  # fault, without matching on message text that the gem is free to reword.
  class FrozenLoopError < StandardError; end

  class << self
    # Enqueue a successor job, raising unless ActiveJob confirms it was actually
    # enqueued. `perform_later` returns `false` when an enqueue callback aborts;
    # left unchecked, callers would commit state (a queued loop, a persisted
    # tool-call row) with no job to advance it. Returns the enqueued job.
    def enqueue!(job_class, *args)
      job = job_class.perform_later(*args)

      unless job.is_a?(ActiveJob::Base) && job.successfully_enqueued?
        raise EnqueueError,
          "Failed to enqueue #{job_class.name}(#{args.map(&:inspect).join(', ')}): " \
          "perform_later returned #{job.inspect} (enqueue aborted?)"
      end

      job
    end

    # Optional host-app hook for the admin dashboard to deep-link a loop's
    # polymorphic subject (which the engine can't route to on its own). A
    # callable taking the loop and returning a URL string, or a Hash
    # { url:, label: }. Left nil by default — the admin degrades to plain text.
    #
    # The callable is invoked plainly (`resolver.call(loop)`), NOT instance_exec'd
    # in a view, so there is no `main_app` proxy in its binding — build paths with
    # `Rails.application.routes.url_helpers`. Return nil for subjects it does not
    # handle, and make it total: an exception here would take down the admin.
    #
    #   SolidLoop.subject_resolver = lambda do |loop|
    #     next nil unless loop.subject_type == "Order"
    #     order = loop.subject or next nil
    #     { url: Rails.application.routes.url_helpers.order_path(order),
    #       label: "Order ##{order.id}" }
    #   end
    attr_accessor :subject_resolver

    # Durable-lease + reaper configuration (see docs/decisions/durable_attempt_lease.md).
    def config
      @config ||= Configuration.new
    end

    # Reap dead/lost LLM turns and repair lost queue rows. Idempotent; safe to
    # run concurrently (each case re-checks its condition under a row lock).
    # Returns the SolidLoop::Reaper::Result. Host installs the recurrence via
    # SolidLoop::ReaperJob — the gem does NOT own a scheduler.
    def reap!(now: Time.current)
      Reaper.new(now: now).call
    end

    # Apply the configured retention windows, deleting aged-out wire-log Events
    # and inbound MCP sessions. A no-op until a host sets `event_retention` /
    # `mcp_inbound_session_retention`. Idempotent; safe to run concurrently.
    # Returns the SolidLoop::Janitor::Result. Host installs the recurrence via
    # SolidLoop::JanitorJob — the gem does NOT own a scheduler.
    def prune!(now: Time.current)
      Janitor.new(now: now).call
    end

    # Timestamp of the last completed `prune!` — the retention counterpart of
    # `last_reaped_at`, for hosts alerting on "has the janitor run recently?".
    # Process-local.
    attr_accessor :last_pruned_at

    # Timestamp of the last successful `reap!` — a liveness health signal for
    # hosts to alert on ("has the reaper run recently?"). nil until the first
    # reap completes. Process-local (each worker tracks its own last run).
    attr_accessor :last_reaped_at

    def llm_middlewares
      @llm_middlewares ||= Pipeline::Builder.new([
        Middlewares::ErrorHandling,
        Middlewares::AgentInitialization,
        Middlewares::MessageBuilding,
        Middlewares::EventLogging,
        Middlewares::NetworkCalling,
        Middlewares::ResponseParsing
      ])
    end

    def tool_middlewares
      @tool_middlewares ||= Pipeline::Builder.new([
        ToolMiddlewares::ErrorHandling,
        ToolMiddlewares::AgentInitialization,
        ToolMiddlewares::EventLogging,
        ToolMiddlewares::ToolExecution,
        ToolMiddlewares::ResponseCreation
      ])
    end

    # Drops the memoized middleware stacks so they are rebuilt from freshly
    # loaded constants. The stacks are memoized on this module, which lives in
    # `lib/` and is therefore NEVER reloaded, while the middleware classes live
    # in the engine's `app/` and ARE reloaded in development. Without this reset
    # the memo keeps class objects from an earlier load: `Array#index` compares
    # by `==`, an old class object is not equal to its reloaded replacement, and
    # every positional Builder call against a current constant fails to find its
    # target. The Engine calls this on `to_prepare`, before host initializers
    # re-apply their own customization.
    def reset_middlewares!
      @llm_middlewares = nil
      @tool_middlewares = nil
    end

    def configure
      yield self
    end
  end
end
