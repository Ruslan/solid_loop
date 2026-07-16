require "rails_helper"

RSpec.describe SolidLoop::Mcp::Server do
  let(:toolset_class) do
    Class.new(SolidLoop::Mcp::Toolset) do
      server_name "rpc"

      tool "echo",
           description: "Echoes input",
           input_schema: { type: "object", properties: { text: { type: "string" } } } do |args, _ctx|
        args["text"].to_s
      end

      tool "whoami",
           description: "Uses the call context",
           input_schema: { type: "object" } do |_args, ctx|
        "agent=#{ctx.agent.inspect} loop=#{ctx.loop.inspect} principal=#{ctx.principal}"
      end
    end
  end

  let(:auth) { ->(token, _request) { token == "s3cr3t" ? "client-7" : nil } }
  let(:app)  { SolidLoop::Mcp.server(toolset_class, auth: auth) }

  # Two principals behind one authorizer: the bearer token maps to the caller.
  let(:multi_auth) do
    ->(token, _request) do
      { "tok-a" => "alice", "tok-b" => "bob" }[token]
    end
  end

  def request_for(target = app)
    Rack::MockRequest.new(target)
  end

  def post_rpc(payload, token: "s3cr3t", session: nil, target: app)
    env = { "CONTENT_TYPE" => "application/json" }
    env["HTTP_AUTHORIZATION"]  = "Bearer #{token}" if token
    env["HTTP_MCP_SESSION_ID"] = session if session
    body = payload.is_a?(String) ? payload : JSON.generate(payload)
    request_for(target).post("/", input: body, **env)
  end

  def build_envelope(method, params = {})
    { jsonrpc: "2.0", id: SecureRandom.uuid, method: method, params: params }
  end

  def initialize_session(target: app)
    response = post_rpc(build_envelope("initialize", { protocolVersion: "2024-11-05" }), target: target)
    response.headers["mcp-session-id"]
  end

  def initialize_session_as(token, target: app)
    response = post_rpc(build_envelope("initialize", { protocolVersion: "2024-11-05" }),
                        token: token, target: target)
    response.headers["mcp-session-id"]
  end

  describe "construction" do
    it "is fail-closed: refuses to build without a callable authorizer" do
      expect { SolidLoop::Mcp.server(toolset_class, auth: "a-token") }
        .to raise_error(ArgumentError, /auth:/)
    end

    it "accepts a toolset instance as well as a class" do
      server = SolidLoop::Mcp.server(toolset_class.new, auth: auth)
      expect(request_for(server).get("/").status).to eq(405)
    end
  end

  describe "authentication" do
    it "rejects a missing Authorization header with an empty 401" do
      response = post_rpc(build_envelope("initialize"), token: nil)

      expect(response.status).to eq(401)
      expect(response.body).to be_empty
    end

    it "rejects a non-bearer scheme without a usable token" do
      calls = []
      probe = ->(token, _request) { calls << token; nil }
      server = SolidLoop::Mcp.server(toolset_class, auth: probe)

      response = request_for(server).post(
        "/", input: JSON.generate(build_envelope("initialize")),
             "HTTP_AUTHORIZATION" => "Token s3cr3t"
      )

      expect(response.status).to eq(401)
      expect(calls).to eq([ nil ])
    end

    it "rejects when the authorizer returns nil" do
      expect(post_rpc(build_envelope("initialize"), token: "wrong").status).to eq(401)
    end

    it "hands the authorizer the raw token and the request" do
      seen = nil
      probe = ->(token, request) { seen = [ token, request.remote_ip ]; :ok }
      server = SolidLoop::Mcp.server(toolset_class, auth: probe)

      request_for(server).post(
        "/", input: JSON.generate(build_envelope("initialize")),
             "HTTP_AUTHORIZATION" => "Bearer s3cr3t", "REMOTE_ADDR" => "10.0.0.9"
      )

      expect(seen).to eq([ "s3cr3t", "10.0.0.9" ])
    end

    it "authenticates DELETE too" do
      expect(request_for(app).delete("/").status).to eq(401)
    end
  end

  describe "HTTP surface" do
    it "answers GET with 405 (no SSE) without consulting the authorizer" do
      calls = []
      probe = ->(token, _request) { calls << token; :ok }
      server = SolidLoop::Mcp.server(toolset_class, auth: probe)

      response = request_for(server).get("/", "HTTP_ACCEPT" => "text/event-stream")

      expect(response.status).to eq(405)
      expect(response.headers["allow"]).to eq("POST, DELETE")
      expect(calls).to be_empty
    end

    it "answers PUT with 405" do
      expect(request_for(app).put("/").status).to eq(405)
    end
  end

  describe "JSON-RPC hygiene" do
    it "answers malformed JSON with a -32700 envelope over HTTP 200" do
      response = post_rpc("{not json")

      expect(response.status).to eq(200)
      body = JSON.parse(response.body)
      expect(body.dig("error", "code")).to eq(-32700)
      expect(body["id"]).to be_nil
    end

    it "rejects batch (array) bodies with -32600" do
      response = post_rpc([ build_envelope("tools/list") ])

      expect(JSON.parse(response.body).dig("error", "code")).to eq(-32600)
    end

    it "rejects envelopes without jsonrpc 2.0 or a string method with -32600" do
      response = post_rpc({ jsonrpc: "1.0", id: 1, method: "tools/list" })
      expect(JSON.parse(response.body).dig("error", "code")).to eq(-32600)

      response = post_rpc({ jsonrpc: "2.0", id: 1 })
      expect(JSON.parse(response.body).dig("error", "code")).to eq(-32600)
    end

    it "returns the toolset's -32601 for unknown methods" do
      response = post_rpc(build_envelope("bogus/method"), session: initialize_session)

      expect(response.status).to eq(200)
      expect(JSON.parse(response.body).dig("error", "code")).to eq(-32601)
    end
  end

  describe "session lifecycle" do
    it "creates an inbound session on initialize and returns a minted Mcp-Session-Id" do
      response = post_rpc(build_envelope("initialize", { protocolVersion: "2024-11-05" }))

      sid = response.headers["mcp-session-id"]
      expect(sid).to be_present
      session = SolidLoop::McpInboundSession.find_by(session_id: sid)
      expect(session.server_name).to eq("rpc")
      expect(session.principal).to eq("client-7")
      expect(session.last_used_at).to be_present
      expect(JSON.parse(response.body).dig("result", "serverInfo", "name")).to eq("rpc")
    end

    it "honors on_initialize session-id minting" do
      stateful = Class.new(toolset_class) do
        def on_initialize(_params, _context)
          "sid-42"
        end
      end
      server = SolidLoop::Mcp.server(stateful, auth: auth)

      sid = initialize_session(target: server)

      expect(sid).to eq("sid-42")
      expect(SolidLoop::McpInboundSession.find_by(session_id: "sid-42")).to be_present
    end

    it "requires the Mcp-Session-Id header after initialize (400 without)" do
      expect(post_rpc(build_envelope("tools/list")).status).to eq(400)
    end

    it "answers 404 for an unknown session id" do
      expect(post_rpc(build_envelope("tools/list"), session: "nope").status).to eq(404)
    end

    it "answers 404 for another server's session id" do
      create(:solid_loop_mcp_inbound_session, server_name: "other", session_id: "foreign-sid")

      expect(post_rpc(build_envelope("tools/list"), session: "foreign-sid").status).to eq(404)
    end

    it "touches last_used_at on use" do
      sid = initialize_session
      session = SolidLoop::McpInboundSession.find_by(session_id: sid)
      session.update!(last_used_at: 1.hour.ago)

      post_rpc(build_envelope("tools/list"), session: sid)

      expect(session.reload.last_used_at).to be > 5.minutes.ago
    end

    it "terminates (but keeps) the session on DELETE and 404s further use" do
      sid = initialize_session

      response = request_for(app).delete(
        "/", "HTTP_AUTHORIZATION" => "Bearer s3cr3t", "HTTP_MCP_SESSION_ID" => sid
      )

      expect(response.status).to eq(204)
      session = SolidLoop::McpInboundSession.find_by(session_id: sid)
      expect(session).to be_terminated
      expect(post_rpc(build_envelope("tools/list"), session: sid).status).to eq(404)
    end

    it "answers DELETE without a session header with 400 and unknown with 404" do
      no_header = request_for(app).delete("/", "HTTP_AUTHORIZATION" => "Bearer s3cr3t")
      unknown   = request_for(app).delete(
        "/", "HTTP_AUTHORIZATION" => "Bearer s3cr3t", "HTTP_MCP_SESSION_ID" => "nope"
      )

      expect(no_header.status).to eq(400)
      expect(unknown.status).to eq(404)
    end

    it "answers notifications with an empty 202 inside a session" do
      response = post_rpc({ jsonrpc: "2.0", method: "notifications/initialized" },
                          session: initialize_session)

      expect(response.status).to eq(202)
      expect(response.body).to be_empty
    end
  end

  describe "principal binding (cross-principal isolation)" do
    let(:app) { SolidLoop::Mcp.server(toolset_class, auth: multi_auth) }

    it "binds the session to the initializing principal's key" do
      sid     = initialize_session_as("tok-a")
      session = SolidLoop::McpInboundSession.find_by(session_id: sid)

      expect(session.principal).to eq("alice")
      expect(session.principal_key).to eq("alice")
      expect(session.mount_key).to eq("rpc")
    end

    it "forbids principal B from USING principal A's session (404, not execution)" do
      sid = initialize_session_as("tok-a")

      response = post_rpc(build_envelope("tools/call", { name: "echo", arguments: { text: "hi" } }),
                          token: "tok-b", session: sid)

      expect(response.status).to eq(404)
      # A never sees B's traffic: no tool call event was recorded on the session.
      names = SolidLoop::McpInboundSession.find_by(session_id: sid).events.pluck(:name)
      expect(names).not_to include("mcp_inbound_tools_call")
    end

    it "forbids principal B from TERMINATING principal A's session" do
      sid = initialize_session_as("tok-a")

      response = request_for(app).delete(
        "/", "HTTP_AUTHORIZATION" => "Bearer tok-b", "HTTP_MCP_SESSION_ID" => sid
      )

      expect(response.status).to eq(404)
      expect(SolidLoop::McpInboundSession.find_by(session_id: sid)).not_to be_terminated
    end

    it "still lets the owning principal use and terminate its own session" do
      sid = initialize_session_as("tok-a")

      use = post_rpc(build_envelope("tools/call", { name: "echo", arguments: { text: "hi" } }),
                     token: "tok-a", session: sid)
      expect(JSON.parse(use.body).dig("result", "content", 0, "text")).to eq("hi")

      del = request_for(app).delete(
        "/", "HTTP_AUTHORIZATION" => "Bearer tok-a", "HTTP_MCP_SESSION_ID" => sid
      )
      expect(del.status).to eq(204)
    end

    it "records the acting principal_key on each inbound event" do
      sid   = initialize_session_as("tok-a")
      event = SolidLoop::McpInboundSession.find_by(session_id: sid).events.sole

      expect(event.principal_key).to eq("alice")
    end

    it "isolates two mounts of the same toolset class by mount:" do
      mount_x = SolidLoop::Mcp.server(toolset_class, auth: multi_auth, mount: "x")
      mount_y = SolidLoop::Mcp.server(toolset_class, auth: multi_auth, mount: "y")

      sid = initialize_session_as("tok-a", target: mount_x)

      # The very same principal + session_id is unknown on the other mount.
      other = post_rpc(build_envelope("tools/list"), token: "tok-a", session: sid, target: mount_y)
      expect(other.status).to eq(404)

      same = post_rpc(build_envelope("tools/list"), token: "tok-a", session: sid, target: mount_x)
      expect(same.status).to eq(200)
    end
  end

  describe "observability" do
    it "records a loop-less event for initialize with envelopes and a wire log" do
      sid   = initialize_session
      event = SolidLoop::McpInboundSession.find_by(session_id: sid).events.sole

      expect(event.name).to eq("mcp_inbound_initialize")
      expect(event.loop_id).to be_nil
      expect(event.http_method).to eq("POST")
      expect(event.request_data["method"]).to eq("initialize")
      expect(event.response_data.dig("result", "serverInfo", "name")).to eq("rpc")
      expect(event.log).to include("request:", "status: 200", "response:")
    end

    it "records events for tool calls, notifications and termination" do
      sid = initialize_session
      post_rpc(build_envelope("tools/call", { name: "echo", arguments: { text: "hi" } }), session: sid)
      post_rpc({ jsonrpc: "2.0", method: "notifications/initialized" }, session: sid)
      request_for(app).delete("/", "HTTP_AUTHORIZATION" => "Bearer s3cr3t", "HTTP_MCP_SESSION_ID" => sid)

      names = SolidLoop::McpInboundSession.find_by(session_id: sid).events.order(:id).pluck(:name)

      expect(names).to eq(%w[
        mcp_inbound_initialize mcp_inbound_tools_call
        mcp_inbound_notifications_initialized mcp_inbound_terminate
      ])
    end
  end

  describe "dispatch into the toolset" do
    it "serves tools/list and tools/call through Toolset#deliver" do
      sid = initialize_session

      response = post_rpc(build_envelope("tools/list"), session: sid)
      names = JSON.parse(response.body).dig("result", "tools").map { |t| t["name"] }
      expect(names).to include("echo", "whoami")

      response = post_rpc(build_envelope("tools/call", { name: "echo", arguments: { text: "hi" } }),
                          session: sid)
      expect(JSON.parse(response.body).dig("result", "content", 0, "text")).to eq("hi")
    end

    it "exposes the principal to handlers with nil agent and loop" do
      response = post_rpc(build_envelope("tools/call", { name: "whoami", arguments: {} }),
                          session: initialize_session)

      text = JSON.parse(response.body).dig("result", "content", 0, "text")
      expect(text).to eq("agent=nil loop=nil principal=client-7")
    end

    it "forwards the session id to deliver" do
      toolset = toolset_class.new
      server  = SolidLoop::Mcp.server(toolset, auth: auth)
      allow(toolset).to receive(:deliver).and_call_original
      sid = initialize_session(target: server)

      post_rpc(build_envelope("tools/list"), session: sid, target: server)

      expect(toolset).to have_received(:deliver)
        .with(kind_of(Hash), session_id: sid, context: kind_of(SolidLoop::Mcp::CallContext))
    end
  end
end
