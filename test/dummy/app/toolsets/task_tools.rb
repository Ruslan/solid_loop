# In-process toolset replacing the former native CheckTaskTool / RaisingTool.
class TaskTools < SolidLoop::Mcp::Toolset
  server_name "tasks"

  tool "check_task",
       description: "Verifies the task completed successfully by checking the output file",
       input_schema: {
         type: "object",
         properties: {
           path: { type: "string", description: "Path of the output file to verify" }
         }
       } do |args, _ctx|
    path = args["path"] || "output.txt"
    "Task verified: #{path} is present and correct"
  end

  # Raises an intentional, user-facing error via PublicToolError so the message
  # is surfaced to the caller/LLM verbatim (an unexpected StandardError would be
  # returned opaquely instead — see Mcp::Toolset#handle_tools_call).
  tool "raise_error",
       description: "Always raises a user-facing error (test fixture for error handling)",
       input_schema: { type: "object", properties: {} } do |_args, _ctx|
    raise SolidLoop::Mcp::Toolset::PublicToolError, "Simulated tool failure"
  end
end
