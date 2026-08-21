# A TestAgent variant that ends its own loop once a tool turn has fully
# succeeded, instead of spending another LLM request on a turn whose only
# content would be "done".
#
# This is the "tools as typed output" recipe from the README, kept here verbatim
# so `spec/integration/host_driven_completion_spec.rb` pins the exact code the
# README hands to hosts. Change one without the other and the spec fails.
class TypedOutputAgent < TestAgent
  # Ends the loop in `completed` when every tool call of the previous assistant
  # turn succeeded.
  #
  # Two details are load-bearing and neither is obvious:
  #
  # 1. It must sit BEFORE `NetworkCalling`, which is where the assistant shell
  #    message is created. Inserted after it, this would leave a `processing`
  #    shell behind that nothing ever finishes.
  # 2. It must NOT call `@app.call(env)` on the completing path. Returning is
  #    what skips the request; transitioning alone would not.
  #
  # `expected_execution_token:` is not decoration. Without it a worker whose
  # generation was already rotated away could complete a loop that a newer
  # generation now owns.
  class CompleteOnFullySuccessfulToolTurn
    def initialize(app)
      @app = app
    end

    def call(env)
      last  = env.loop.messages.where(role: "assistant").order(id: :desc).first
      calls = last&.tool_calls.to_a

      if calls.any? && calls.all?(&:is_success)
        env.loop.transition_status(
          from: :running,
          to: :completed,
          expected_execution_token: env.execution_token,
          execution_token: nil,
          lease_expires_at: nil
        )
        return
      end

      @app.call(env)
    end
  end

  def configure_llm_middlewares(builder)
    super

    builder.insert_after(
      SolidLoop::Middlewares::AgentInitialization,
      CompleteOnFullySuccessfulToolTurn
    )
  end
end
