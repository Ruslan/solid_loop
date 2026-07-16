require "solid_loop/version"
require "solid_loop/engine"
require "solid_loop/mcp_client"
require "solid_loop/configuration"
require "solid_loop/lease_renewer"
require "solid_loop/lease_heartbeat"
require "solid_loop/reaper"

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

    def configure
      yield self
    end
  end
end
