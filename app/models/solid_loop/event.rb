module SolidLoop
  class Event < ApplicationRecord
    # Optional: inbound MCP events (Mcp::Server) have no loop.
    belongs_to :loop, class_name: "SolidLoop::Loop", inverse_of: :events, optional: true
    belongs_to :eventable, polymorphic: true
  end
end
