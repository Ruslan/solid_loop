module SolidLoop
  module ToolMiddlewares
    class ResponseCreation
      def initialize(app)
        @app = app
      end

      def call(env)
        # 1. Create the tool response message
        env.loop.messages.create!(
          role: "tool",
          content: env.result,
          tool_call_id: env.tool_call.tool_call_id,
          status: "success"
        )

        # 2. Use a lock on the parent assistant message to avoid race conditions when checking completion
        env.message.with_lock do
          # Count how many tool results are now present in the message history for THIS assistant message
          tc_ids = env.message.tool_calls.pluck(:tool_call_id)
          tool_messages_count = env.loop.messages.where(role: :tool, tool_call_id: tc_ids).count
          
          # If all requested tools have their results in the messages table
          if tool_messages_count == tc_ids.size
            # Ensure we only trigger completion once
            # Note: metadata is a JSONB field, we use a flag to track enqueuing
            unless env.message.metadata["completion_enqueued"]
              env.message.metadata["completion_enqueued"] = true
              env.message.save!
              
              # Continue the loop
              SolidLoop::LlmCompletionJob.perform_later(env.loop.id)
            end
          end
        end

        @app.call(env)
      end
    end
  end
end
