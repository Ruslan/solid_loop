require "rails_helper"

# The extension surface an external MCP server needs from a Toolset: ping,
# a configurable serverInfo.version, database-backed catalogs, and envelope
# builders that a `deliver` override may safely call.
RSpec.describe SolidLoop::Mcp::Toolset, "extension points" do
  def rpc(method, params = nil, id: 1)
    { "jsonrpc" => "2.0", "id" => id, "method" => method }.tap do |r|
      r["params"] = params if params
    end
  end

  describe "ping" do
    let(:toolset) do
      Class.new(described_class) do
        server_name "pinged"
      end.new
    end

    it "answers with an empty result, not method-not-found" do
      result = toolset.deliver(rpc("ping"))

      expect(result.body["result"]).to eq({})
      expect(result.body["error"]).to be_nil
      expect(result.body["id"]).to eq(1)
    end

    it "still rejects genuinely unknown methods" do
      result = toolset.deliver(rpc("resources/list"))

      expect(result.body.dig("error", "code")).to eq(-32601)
    end
  end

  describe "server_version" do
    it "defaults to the gem version" do
      toolset = Class.new(described_class) { server_name "defaulted" }.new

      info = toolset.deliver(rpc("initialize")).body.dig("result", "serverInfo")
      expect(info["version"]).to eq(SolidLoop::VERSION)
    end

    it "reports the host's own version when declared" do
      toolset = Class.new(described_class) do
        server_name    "search"
        server_version "1.0.0"
      end.new

      info = toolset.deliver(rpc("initialize")).body.dig("result", "serverInfo")
      expect(info).to eq("name" => "search", "version" => "1.0.0")
    end

    it "is inherited by subclasses" do
      parent = Class.new(described_class) do
        server_name    "search"
        server_version "2.5.0"
      end
      child = Class.new(parent)

      expect(child.server_version).to eq("2.5.0")
    end
  end

  describe "dynamic catalogs" do
    # Stands in for a host whose prompts live in the database and change without
    # a deploy: the array is mutated between requests.
    let(:rows) { [ { name: "audit", body: "Audit %{period}." } ] }

    let(:toolset) do
      table = rows
      Class.new(described_class) do
        server_name "dynamic"

        define_method(:available_prompts) do
          table.each_with_object({}) do |row, acc|
            acc[row[:name]] = SolidLoop::Mcp::Toolset::PromptDefinition.new(
              name:        row[:name],
              description: "from the database",
              arguments:   [ { name: "period", description: "e.g. 2026-Q1", required: true } ],
              handler:     ->(args, _ctx) { format(row[:body], period: args["period"]) }
            )
          end
        end
      end.new
    end

    it "advertises the prompts capability from the dynamic source" do
      caps = toolset.deliver(rpc("initialize")).body.dig("result", "capabilities")
      expect(caps).to have_key("prompts")
    end

    it "lists and serves prompts that were never declared with the DSL" do
      listed = toolset.deliver(rpc("prompts/list")).body.dig("result", "prompts")
      expect(listed.map { |p| p["name"] }).to eq([ "audit" ])

      result = toolset.deliver(rpc("prompts/get", { "name" => "audit", "arguments" => { "period" => "2026-Q1" } }))
      expect(result.body.dig("result", "messages", 0, "content", "text")).to eq("Audit 2026-Q1.")
    end

    it "picks up a prompt added after the class was loaded" do
      rows << { name: "recon", body: "Reconcile." }

      listed = toolset.deliver(rpc("prompts/list")).body.dig("result", "prompts")
      expect(listed.map { |p| p["name"] }).to contain_exactly("audit", "recon")
    end

    it "still validates required arguments for a dynamic prompt" do
      result = toolset.deliver(rpc("prompts/get", { "name" => "audit", "arguments" => {} }))

      expect(result.body.dig("error", "code")).to eq(-32602)
      expect(result.body.dig("error", "message")).to include("period")
    end

    it "supports a dynamic tool catalog too" do
      dynamic = Class.new(described_class) do
        server_name "dyn_tools"

        def available_tools
          {
            "now" => SolidLoop::Mcp::Toolset::ToolDefinition.new(
              name: "now", description: "Current marker", input_schema: { type: "object" },
              handler: ->(_args, _ctx) { "marker" }
            )
          }
        end
      end.new

      expect(dynamic.deliver(rpc("tools/list")).body.dig("result", "tools").map { |t| t["name"] }).to eq([ "now" ])
      expect(dynamic.deliver(rpc("tools/call", { "name" => "now" })).body.dig("result", "content", 0, "text")).to eq("marker")
      expect(dynamic.deliver(rpc("tools/call", { "name" => "gone" })).body.dig("error", "code")).to eq(-32602)
    end
  end

  describe "public envelope helpers" do
    let(:toolset) do
      Class.new(described_class) do
        server_name "extended"

        # The documented shape of a `deliver` override: answer one extra method
        # using ONLY public API, delegate everything else.
        def deliver(payload, session_id: nil, context: nil)
          request = json_boundary(payload)
          return super unless request["method"] == "resources/list"

          SolidLoop::Mcp::Result.new(
            body:         success_envelope(request, "resources" => []),
            session_id:   session_id,
            raw_request:  payload,
            raw_response: nil,
            status:       200
          )
        end
      end.new
    end

    it "exposes the builders an override needs" do
      %i[success_envelope error_envelope json_boundary tool_result].each do |name|
        expect(described_class.public_method_defined?(name)).to be(true), "#{name} must be public API"
      end
    end

    it "lets an override answer an extra method without touching private state" do
      result = toolset.deliver(rpc("resources/list"))

      expect(result.body["result"]).to eq("resources" => [])
    end

    it "still delegates everything else to super" do
      expect(toolset.deliver(rpc("ping")).body["result"]).to eq({})
    end
  end
end
