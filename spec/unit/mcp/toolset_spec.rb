require "rails_helper"

RSpec.describe SolidLoop::Mcp::Toolset do
  let(:toolset_class) do
    Class.new(described_class) do
      server_name "search"

      tool "echo",
           description: "Echoes input",
           input_schema: { type: "object", properties: { text: { type: "string" } } } do |args, _ctx|
        args["text"].to_s
      end

      tool "report",
           description: "Returns a hash",
           input_schema: { type: "object" } do |_args, _ctx|
        { total: 5, items: [ 1, 2 ] }
      end

      tool "boom",
           description: "Raises",
           input_schema: { type: "object" } do |_args, _ctx|
        raise "kaput SELECT * FROM secrets"
      end

      tool "public_boom",
           description: "Raises a user-facing error",
           input_schema: { type: "object" } do |_args, _ctx|
        raise SolidLoop::Mcp::Toolset::PublicToolError, "value must be positive"
      end

      tool "typed",
           description: "Requires typed args",
           input_schema: {
             type: "object",
             properties: { count: { type: "integer" }, name: { type: "string" } },
             required: [ "count" ]
           } do |args, _ctx|
        "count=#{args['count']}"
      end

      tool "whoami",
           description: "Uses the call context",
           input_schema: { type: "object" } do |_args, ctx|
        "agent=#{ctx.agent} loop=#{ctx.loop}"
      end
    end
  end

  subject(:toolset) { toolset_class.new }

  def build_envelope(method, params = {})
    { jsonrpc: "2.0", id: SecureRandom.uuid, method: method, params: params }
  end

  it_behaves_like "a solid_loop mcp transport" do
    let(:transport) { toolset_class.new }
    let(:known_tool_name) { "echo" }
    let(:stateless_transport) { true }
  end

  describe "DSL" do
    it "requires a block for every tool" do
      expect {
        Class.new(described_class) { tool "no_block", description: "x", input_schema: {} }
      }.to raise_error(ArgumentError, /requires a block/)
    end

    it "defaults server_name to the demodulized underscored class name" do
      stub_const("SearchTools", Class.new(described_class))
      expect(SearchTools.server_name).to eq("search_tools")
    end

    it "inherits an explicitly set server_name" do
      child = Class.new(toolset_class)
      expect(child.server_name).to eq("search")

      renamed = Class.new(toolset_class) { server_name "search_v2" }
      expect(renamed.server_name).to eq("search_v2")
      expect(toolset_class.server_name).to eq("search")
    end

    it "inherits parent tools without leaking child tools back" do
      child = Class.new(toolset_class) do
        tool "extra", description: "Child-only", input_schema: { type: "object" } do |_a, _c|
          "extra"
        end
      end

      expect(child.tools.keys).to include("echo", "extra")
      expect(toolset_class.tools.keys).not_to include("extra")
    end
  end

  describe "initialize" do
    it "reports the server name and stays stateless by default" do
      result = toolset.deliver(build_envelope("initialize", { protocolVersion: "2024-11-05" }))

      expect(result.session_id).to be_nil
      expect(result.status).to eq(200)
      expect(result.body.dig("result", "serverInfo", "name")).to eq("search")
      expect(result.body.dig("result", "capabilities")).to have_key("tools")
    end

    it "lets on_initialize mint a session id" do
      stateful = Class.new(toolset_class) do
        def on_initialize(_params, _context)
          "sid-42"
        end
      end

      result = stateful.new.deliver(build_envelope("initialize"))
      expect(result.session_id).to eq("sid-42")
    end
  end

  describe "tools/list" do
    it "generates specs from the declarations with string keys" do
      result = toolset.deliver(build_envelope("tools/list"))
      tools  = result.body.dig("result", "tools")

      echo = tools.find { |t| t["name"] == "echo" }
      expect(echo["description"]).to eq("Echoes input")
      expect(echo["inputSchema"]).to eq(
        "type" => "object", "properties" => { "text" => { "type" => "string" } }
      )
    end
  end

  describe "tools/call" do
    it "passes string-keyed arguments exactly as they would arrive over HTTP" do
      result = toolset.deliver(
        build_envelope("tools/call", { name: "echo", arguments: { text: "hi" } })
      )

      expect(result.body.dig("result", "content")).to eq([ { "type" => "text", "text" => "hi" } ])
      expect(result.body.dig("result", "isError")).to be_nil
    end

    it "passes the CallContext to the block" do
      context = SolidLoop::Mcp::CallContext.new(agent: "the-agent", loop: "the-loop")
      result  = toolset.deliver(
        build_envelope("tools/call", { name: "whoami", arguments: {} }), context: context
      )

      expect(result.body.dig("result", "content", 0, "text")).to eq("agent=the-agent loop=the-loop")
    end

    it "surfaces the wire _meta idempotency key on the CallContext" do
      context = SolidLoop::Mcp::CallContext.new(principal: "client-7")
      toolset.deliver(
        build_envelope("tools/call", {
          name: "echo",
          arguments: { text: "hi" },
          _meta: { "solidloop/idempotencyKey" => "solid_loop:tool_call:7" }
        }),
        context: context
      )

      expect(context.idempotency_key).to eq("solid_loop:tool_call:7")
    end

    it "does not overwrite an idempotency key already present on the context" do
      context = SolidLoop::Mcp::CallContext.new(idempotency_key: "preset")
      toolset.deliver(
        build_envelope("tools/call", {
          name: "echo",
          arguments: { text: "hi" },
          _meta: { "solidloop/idempotencyKey" => "wire" }
        }),
        context: context
      )

      expect(context.idempotency_key).to eq("preset")
    end

    it "serializes Hash results to JSON text content and structuredContent" do
      result = toolset.deliver(build_envelope("tools/call", { name: "report", arguments: {} }))

      expect(result.body.dig("result", "content", 0, "text")).to eq('{"total":5,"items":[1,2]}')
      expect(result.body.dig("result", "structuredContent")).to eq("total" => 5, "items" => [ 1, 2 ])
    end

    it "returns an OPAQUE isError result for an unexpected exception (no leak)" do
      result = toolset.deliver(build_envelope("tools/call", { name: "boom", arguments: {} }))

      expect(result.status).to eq(200)
      expect(result.body.dig("result", "isError")).to be(true)
      text = result.body.dig("result", "content", 0, "text")
      expect(text).to eq(SolidLoop::Mcp::Toolset::OPAQUE_TOOL_ERROR)
      expect(text).not_to include("kaput", "SELECT", "secrets")
    end

    it "passes an intentional PublicToolError message through verbatim" do
      result = toolset.deliver(build_envelope("tools/call", { name: "public_boom", arguments: {} }))

      expect(result.body.dig("result", "isError")).to be(true)
      expect(result.body.dig("result", "content", 0, "text")).to eq("value must be positive")
    end

    it "rejects arguments missing a required field with -32602 before dispatch" do
      result = toolset.deliver(build_envelope("tools/call", { name: "typed", arguments: {} }))

      expect(result.body.dig("error", "code")).to eq(-32602)
      expect(result.body.dig("error", "message")).to include("count")
      expect(result.body.dig("result")).to be_nil
    end

    it "rejects a wrong-typed argument with -32602" do
      result = toolset.deliver(
        build_envelope("tools/call", { name: "typed", arguments: { count: "not-a-number" } })
      )

      expect(result.body.dig("error", "code")).to eq(-32602)
      expect(result.body.dig("error", "message")).to include("count")
    end

    it "accepts arguments that satisfy the declared schema" do
      result = toolset.deliver(
        build_envelope("tools/call", { name: "typed", arguments: { count: 3 } })
      )

      expect(result.body.dig("result", "content", 0, "text")).to eq("count=3")
    end

    it "returns a JSON-RPC error envelope for an unknown tool" do
      result = toolset.deliver(build_envelope("tools/call", { name: "nope", arguments: {} }))

      expect(result.body.dig("error", "code")).to eq(-32602)
      expect(result.body.dig("error", "message")).to include("nope")
    end
  end

  it "returns a JSON-RPC error envelope for an unknown method" do
    result = toolset.deliver(build_envelope("bogus/method"))

    expect(result.body.dig("error", "code")).to eq(-32601)
  end

  describe "prompts" do
    let(:prompted_class) do
      Class.new(toolset_class) do
        prompt "audit",
               description: "Audit skeleton",
               arguments: [ { name: "period", description: "e.g. 2026-Q1", required: true } ] do |args, ctx|
          "Audit #{args['period']} as #{ctx&.principal}"
        end

        prompt "prebuilt", description: "Ready-made messages" do |_args, _ctx|
          [ { role: "assistant", content: { type: "text", text: "ready" } } ]
        end

        prompt "boom", description: "Raises" do |_args, _ctx|
          raise "kaput db=postgres://secret"
        end

        prompt "public_boom", description: "Raises a user-facing error" do |_args, _ctx|
          raise SolidLoop::Mcp::Toolset::PublicToolError, "period is required"
        end
      end
    end

    subject(:toolset) { prompted_class.new }

    it "requires a block for every prompt" do
      expect {
        Class.new(described_class) { prompt "no_block", description: "x" }
      }.to raise_error(ArgumentError, /requires a block/)
    end

    it "advertises the prompts capability only when prompts are declared" do
      bare = toolset_class.new.deliver(build_envelope("initialize"))
      expect(bare.body.dig("result", "capabilities")).not_to have_key("prompts")

      result = toolset.deliver(build_envelope("initialize"))
      expect(result.body.dig("result", "capabilities")).to have_key("prompts")
    end

    it "inherits prompts without leaking them back to the parent" do
      expect(prompted_class.prompts.keys).to include("audit")
      expect(toolset_class.prompts).to be_empty
    end

    it "lists prompt specs with string keys" do
      result = toolset.deliver(build_envelope("prompts/list"))
      audit  = result.body.dig("result", "prompts").find { |p| p["name"] == "audit" }

      expect(audit["description"]).to eq("Audit skeleton")
      expect(audit["arguments"]).to eq([
        { "name" => "period", "description" => "e.g. 2026-Q1", "required" => true }
      ])
    end

    it "serves prompts/get, wrapping a String into a single user message" do
      context = SolidLoop::Mcp::CallContext.new(principal: "client-7")
      result  = toolset.deliver(
        build_envelope("prompts/get", { name: "audit", arguments: { period: "2026-Q1" } }),
        context: context
      )

      expect(result.body.dig("result", "description")).to eq("Audit skeleton")
      expect(result.body.dig("result", "messages")).to eq([
        { "role" => "user", "content" => { "type" => "text", "text" => "Audit 2026-Q1 as client-7" } }
      ])
    end

    it "passes a ready-made messages array through with string keys" do
      result = toolset.deliver(build_envelope("prompts/get", { name: "prebuilt" }))

      expect(result.body.dig("result", "messages")).to eq([
        { "role" => "assistant", "content" => { "type" => "text", "text" => "ready" } }
      ])
    end

    it "rejects a call missing required arguments with -32602" do
      result = toolset.deliver(build_envelope("prompts/get", { name: "audit", arguments: {} }))

      expect(result.body.dig("error", "code")).to eq(-32602)
      expect(result.body.dig("error", "message")).to include("period")
    end

    it "rejects an unknown prompt with -32602" do
      result = toolset.deliver(build_envelope("prompts/get", { name: "nope" }))

      expect(result.body.dig("error", "code")).to eq(-32602)
    end

    it "turns an unexpected handler exception into an OPAQUE -32603 (no leak)" do
      result = toolset.deliver(build_envelope("prompts/get", { name: "boom" }))

      expect(result.body.dig("error", "code")).to eq(-32603)
      message = result.body.dig("error", "message")
      expect(message).to eq(SolidLoop::Mcp::Toolset::OPAQUE_TOOL_ERROR)
      expect(message).not_to include("kaput", "postgres", "secret")
    end

    it "passes an intentional PublicToolError through as a -32603 message" do
      result = toolset.deliver(build_envelope("prompts/get", { name: "public_boom" }))

      expect(result.body.dig("error", "code")).to eq(-32603)
      expect(result.body.dig("error", "message")).to eq("period is required")
    end
  end
end
