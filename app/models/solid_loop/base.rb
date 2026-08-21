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

    # How previous turns' reasoning is sent back to the model. `nil` (the
    # default) defers to the dialect, which picks the shape its provider
    # actually has a slot for — `"reasoning_content"` on `open_ai`, `:xml`
    # elsewhere. Return an explicit array to override, including `[]` to send no
    # reasoning back at all.
    #
    # This matters more than it looks. `:xml` welds every past thought into the
    # assistant message body, where it is billed as prompt tokens on every
    # subsequent turn and compounds: measured agent loops were spending 40% of
    # their context window on repacked reasoning that the chat template then
    # discarded. See docs/decisions/reasoning_persistence.md.
    def reasoning_strategies
      nil
    end

    def mcp_principal
      subject
    end

    # How hard the model should think, when the provider exposes that as a
    # discrete level. `nil` (the default) sends nothing and leaves the provider's
    # own default in place. Each dialect renders it into its native shape:
    #
    #   open_ai    reasoning_effort: "low"
    #   anthropic  output_config: { effort: "low" }
    #   gemini     generationConfig.thinkingConfig.thinkingLevel: "LOW"
    #
    # The accepted levels differ by provider (OpenAI-compatible endpoints take
    # minimal/low/medium/high; Anthropic adds xhigh and max; Gemini takes
    # LOW/MEDIUM/HIGH), so the value is passed through rather than validated
    # here — the provider is the authority on its own vocabulary.
    def reasoning_effort
      nil
    end

    # Cap on generated tokens, sent as `max_tokens` when set. `nil` (the default)
    # sends NOTHING — the provider applies its own default, which is what most
    # OpenAI-compatible endpoints want; a gem-chosen number would silently
    # truncate responses that were previously uncapped. Override to opt in.
    def max_tokens
      nil
    end

    # Extra provider payload keys, deep-merged OVER the built payload right
    # before the dialect renders it. The built payload is otherwise closed
    # (model, messages, stream, tools), so this is the seam for anything the
    # gem does not model itself: `reasoning_effort`, `temperature`, `top_p`,
    # `max_tokens`, provider-specific extensions.
    #
    #   def llm_params
    #     { reasoning_effort: "low", temperature: 0.2 }
    #   end
    #
    # Merged last, so a host can also override a key the gem set (e.g. force
    # `stream: false` for one agent). Keys reach the wire as written for the
    # OpenAI dialect; the Anthropic and Gemini dialects re-render the payload,
    # so only keys those dialects read survive there.
    def llm_params
      {}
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

    # Budget of ACTUAL WORK — LLM generation plus tool execution — not wall clock
    # since the loop was created. Time spent paused, failed, or queued does not
    # count against it (see `Loop#work_duration`).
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

    # `from:` narrows which statuses may be resumed, defaulting to all of
    # SolidLoop::Loop::RESUMABLE_STATUSES. A caller that means "restart what
    # stalled" should pass `from: %i[paused failed]`: the default also re-enters
    # a `completed` loop, which is right for continuing a conversation and wrong
    # for anything that has already reported a final result — a benchmark run,
    # a settled ticket — where the resumed turn silently appends to it.
    #
    # Returns false when the loop is not in an accepted status, exactly as
    # before; passing a status that can NEVER be resumed (`running`, `queued`) is
    # a caller error and raises, because it would otherwise no-op forever.
    def resume!(from: SolidLoop::Loop::RESUMABLE_STATUSES)
      accepted = Array(from).map(&:to_s)
      unknown  = accepted - SolidLoop::Loop::RESUMABLE_STATUSES
      if unknown.any?
        raise ArgumentError,
          "resume! cannot accept #{unknown.join(', ')}; " \
          "resumable statuses are #{SolidLoop::Loop::RESUMABLE_STATUSES.join(', ')}"
      end

      # State advancement and dispatch commit atomically inside the lock's
      # transaction (same-database transactional job backend): a crash leaves
      # neither a running loop without jobs nor jobs for a rolled-back resume.
      loop_record.with_lock do
        raise SolidLoop::FrozenLoopError, "Unfreeze in admin UI before resuming this loop" if loop_record.admin_frozen?
        return false unless accepted.include?(loop_record.status)

        # Mirror of `pause!`'s cleanup. Any assistant shell still `processing`
        # here belongs to a DEAD generation by construction — none of the
        # resumable statuses has a live turn — and nothing else will ever finish
        # it: the graceful-error path in Middlewares::ErrorHandling only
        # finalizes the shell its own attempt created, and its token-fenced CAS
        # no-ops entirely once a resume has rotated the generation, which leaves
        # that shell orphaned. It stays hidden (born-hidden protocol) so a
        # partial never re-enters a retried turn as history; marking it failed
        # keeps `processing` meaning "a turn is actually in flight" instead of
        # accumulating phantoms in the admin UI.
        loop_record.messages.where(role: "assistant", status: "processing").find_each do |shell|
          shell.update!(status: "failed", is_hidden: true)
        end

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
