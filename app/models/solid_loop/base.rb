module SolidLoop
  class Base
    class << self
      attr_accessor :llm_provider
    end

    attr_reader :loop_record, :subject

    def initialize(loop_record)
      @loop_record = loop_record
      @subject = loop_record.subject
    end

    def self.create!(subject:, message:, system_prompt: nil, **state)
      loop_record = SolidLoop::Loop.create!(
        subject: subject,
        agent_class_name: name,
        state: state
      )

      agent_instance = new(loop_record)

      system_prompt_content = system_prompt || begin
        agent_instance.system_prompt
      rescue NotImplementedError
        nil
      end

      if system_prompt_content.present?
        loop_record.messages.create!(role: "system", content: system_prompt_content)
      end

      loop_record.messages.create!(role: "user", content: message)

      loop_record
    end

    def self.start!(subject:, message:, system_prompt: nil, **state)
      loop_record = create!(subject: subject, message: message, system_prompt: system_prompt, **state)

      # State advancement and dispatch commit atomically (same-database
      # transactional job backend): no queued loop without its job.
      loop_record.transaction do
        loop_record.update!(status: "queued")
        SolidLoop.enqueue!(LlmCompletionJob, loop_record.id)
      end

      loop_record
    end

    def mcps
      []
    end

    def configure_llm_middlewares(builder)
    end

    def configure_tool_middlewares(builder)
    end

    def refresh_mcp_tools?
      false
    end

    def streaming?
      true # Default backwards compatibility
    end

    # When false (default), all of a turn's tool calls are enqueued at once and
    # run in parallel across workers. When true, they run strictly one-at-a-time
    # in model order (the next call is enqueued only after the previous result
    # lands), and the execution-boundary guard rejects out-of-order jobs.
    #
    # HITL / per-tool approval gating is cleanest with `true`: a single in-flight
    # tool at a time means an approval decision has one unambiguous step to gate.
    def sequential_tool_calls?
      false
    end

    def llm_adapter_name
      :native
    end

    def llm_dialect_name
      :open_ai
    end

    def reasoning_strategies
      # Default to the most robust method for returning thoughts: XML wrapping
      [ :xml ]
    end

    def mcp_principal
      subject
    end

    def max_tokens
      16 * 1024 # Default
    end

    def max_steps
      100
    end

    def max_total_tokens
      1_000_000
    end

    def max_cost
      10.0
    end

    def max_duration
      2.hours
    end

    def system_prompt
      raise NotImplementedError, "You must implement #system_prompt in #{self.class.name}"
    end

    def on_message_created(message)
      # Hook called whenever a new message is created in the loop.
    end

    def on_mcp_session_initialized(mcp_session)
      # Hook called when an MCP session is established for the agent.
    end

    def pause!
      # Cleanup 6 — pausing synchronously fails+hides any orphaned `processing`
      # assistant shell (born-hidden shell protocol) inside the same transition
      # txn, so no paused loop retains a hidden `processing` shell. The block runs
      # under the loop lock.
      loop_record.transition_status(
        from: SolidLoop::Loop::ACTIVE_STATUSES,
        to: :paused,
        execution_token: nil,
        lease_expires_at: nil
      ) do
        loop_record.messages.where(role: "assistant", status: "processing").find_each do |shell|
          shell.update!(status: "failed", is_hidden: true)
        end
      end
    end

    def resume!
      # State advancement and dispatch commit atomically inside the lock's
      # transaction (same-database transactional job backend): a crash leaves
      # neither a running loop without jobs nor jobs for a rolled-back resume.
      loop_record.with_lock do
        raise StandardError, "Unfreeze in admin UI before resuming this loop" if loop_record.admin_frozen?
        return false unless loop_record.init? || loop_record.paused? || loop_record.failed? || loop_record.completed?

        pending_tool_calls = loop_record.unresolved_tool_calls.to_a
        if pending_tool_calls.any?
          token = SecureRandom.uuid
          # Tool phase: running with a token but NO LLM lease (lease NULL marks
          # "not an in-flight LLM turn"; the reaper's case 3 guard leaves a
          # tool-phase loop with unresolved calls untouched — the per-tool lease
          # reclaim owns that path).
          loop_record.update!(status: :running, error_message: nil, execution_token: token, lease_expires_at: nil)
          # Revoke any per-tool lease left by the paused/failed generation. The
          # fresh generation owns these calls now; without this a stale (but not
          # yet time-expired) lease from the previous worker would make the
          # re-enqueued job's claim CAS no-op, stranding the resumed tool. Only
          # UNEXECUTED calls carry a live-ish lease worth clearing; executed ones
          # already NULL it at their checkpoint. (Finding 9: resume uses a fresh
          # generation + the stable key; the old worker's late write is already
          # fenced out by the rotated execution_token.)
          SolidLoop::ToolCall
            .where(id: pending_tool_calls.map(&:id), executed_at: nil)
            .update_all(lease_token: nil, leased_until: nil, updated_at: Time.current)
          # Mirror the emission policy: sequential agents re-enter one call at a
          # time (ResponseCreation chains the rest); parallel agents re-enter
          # every unresolved call so a multi-call turn cannot stall on resume.
          calls = sequential_tool_calls? ? pending_tool_calls.first(1) : pending_tool_calls
          calls.each { |tool_call| SolidLoop.enqueue!(ToolExecutionJob, tool_call.id, token) }
        else
          # Cleanup 4 — the no-unresolved-tools branch re-queues an LLM turn; the
          # non-`running` target (queued) must NULL lease_expires_at so the DB
          # CHECK holds and the reaper doesn't treat it as an in-flight LLM turn.
          loop_record.update!(status: :queued, error_message: nil, execution_token: nil, lease_expires_at: nil)
          SolidLoop.enqueue!(LlmCompletionJob, loop_record.id)
        end
      end

      true
    end
  end
end
