# In-process toolset for the durable-tool-lease specs. Each tool records
# every invocation (keyed by the stable ToolCall idempotency key delivered on the
# CallContext) into a process-local registry so a spec can assert how many times
# the side effect actually ran and that the stable key is identical across a
# reclaim/reinvocation.
class LeaseToolTools < SolidLoop::Mcp::Toolset
  server_name "lease_tools"

  # Process-local invocation log. INVOCATIONS[key] => count of side-effects.
  INVOCATIONS = Concurrent::Hash.new
  # Optional gate: a spec can install a callable that runs INSIDE the tool body
  # (after the side effect is recorded) to block until signalled, simulating a
  # long-running tool during which a pause/reclaim occurs.
  GATE = Concurrent::Hash.new

  def self.reset!
    INVOCATIONS.clear
    GATE.clear
  end

  def self.invocations_for(key)
    INVOCATIONS[key].to_i
  end

  tool "record_task",
       description: "Records an idempotent side effect keyed by the stable ToolCall key",
       input_schema: {
         type: "object",
         properties: { label: { type: "string" } }
       } do |args, ctx|
    key = ctx.idempotency_key
    # The side effect: bump the invocation count for this stable key. A crash
    # AFTER this line but BEFORE SolidLoop's executed_at checkpoint means a
    # reclaim re-runs the body — the count grows, but the canonical result is
    # written exactly once (fenced).
    LeaseToolTools::INVOCATIONS[key] = LeaseToolTools::INVOCATIONS[key].to_i + 1

    gate = LeaseToolTools::GATE[key]
    gate.call if gate.respond_to?(:call)

    "recorded #{args['label'] || 'task'} (invocations=#{LeaseToolTools::INVOCATIONS[key]})"
  end
end
