# A minimal, MCP-free TestAgent used by the durable-lease + reaper specs. The
# real TestAgent wires remote MCPs (http://mcp.local) that these specs do not
# stub; this variant returns no MCPs so the LLM turn runs against the WebMock
# LLM emulator alone.
class LeaseTestAgent < TestAgent
  def mcps
    []
  end

  def refresh_mcp_tools?
    false
  end
end
