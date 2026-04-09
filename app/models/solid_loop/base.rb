module SolidLoop
  class Base
    class << self
      attr_accessor :tools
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

      loop_record.update!(status: "queued")
      LlmCompletionJob.perform_later(loop_record.id)

      loop_record
    end

    def mcps
      []
    end

    def refresh_mcp_tools?
      false
    end

    def streaming?
      true # Default backwards compatibility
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

    def max_tokens
      16 * 1024 # Default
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
      loop_record.update!(status: "paused")
    end

    def resume!
      if loop_record.init? || loop_record.paused? || loop_record.failed? || loop_record.completed?
        loop_record.update!(status: "queued", error_message: nil)
        LlmCompletionJob.perform_later(loop_record.id)
        true
      else
        false
      end
    end
  end
end
