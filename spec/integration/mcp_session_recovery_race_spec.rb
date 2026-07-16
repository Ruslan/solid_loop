require "rails_helper"

# Finding #17: two parallel tool calls that both see "session invalid" must NOT
# each initialize a replacement session and blindly overwrite the shared
# McpSession row. Recovery serializes on the row (with_lock); the loser adopts
# the winner's replacement instead of minting a second one.
RSpec.describe "MCP session recovery under concurrency", type: :model do
  # Opt out of transactional fixtures at CLASS scope so the two threads land on
  # distinct Postgres backends and `session.with_lock` genuinely contends.
  self.use_transactional_tests = false

  let(:mcp_url) { "http://mcp.local" }

  let!(:loop_record) { create(:solid_loop_loop, agent_class_name: "TestAgent") }
  let(:agent)        { loop_record.agent }
  let!(:mcp_session) do
    create(:solid_loop_mcp_session, loop: loop_record, mcp_name: "main", session_id: "stale-sid")
  end
  let!(:mcp_tool) { create(:solid_loop_mcp_tool, mcp_session: mcp_session, name: "list_files") }

  after do
    SolidLoop::McpTool.delete_all
    SolidLoop::McpSession.delete_all
    SolidLoop::ToolCall.delete_all
    SolidLoop::Message.delete_all
    SolidLoop::Event.delete_all
    SolidLoop::Loop.delete_all
  end

  def stub_mcp
    init_count = Concurrent::AtomicFixnum.new(0)

    WebMock.stub_request(:post, mcp_url).to_return do |request|
      body   = JSON.parse(request.body)
      method = body["method"]
      sid    = request.headers["Mcp-Session-Id"]

      if method == "initialize"
        n = init_count.increment
        {
          status:  200,
          headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "fresh-sid-#{n}" },
          body:    { jsonrpc: "2.0", id: body["id"], result: { serverInfo: { name: "main" } } }.to_json
        }
      elsif method == "tools/call" && sid == "stale-sid"
        # The stale session is invalid -> triggers McpSessionInvalidError.
        { status: 404, headers: { "Content-Type" => "application/json" }, body: { error: "gone" }.to_json }
      elsif method == "tools/call"
        {
          status:  200,
          headers: { "Content-Type" => "application/json" },
          body:    {
            jsonrpc: "2.0", id: body["id"],
            result:  { content: [ { type: "text", text: "ok on #{sid}" } ] }
          }.to_json
        }
      else
        { status: 200, headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", id: body["id"], result: {} }.to_json }
      end
    end

    init_count
  end

  it "yields exactly one replacement session — the loser adopts the winner" do
    init_count = stub_mcp

    backends = Queue.new
    barrier  = Concurrent::CyclicBarrier.new(2)
    results  = Queue.new

    workers = Array.new(2) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |c|
          backends << c.select_value("SELECT pg_backend_pid()")
          # Each thread loads its OWN McpSession/McpTool objects on its own
          # connection, mirroring two parallel ToolExecutionJobs.
          tool = SolidLoop::McpTool.find(mcp_tool.id)
          barrier.wait
          results << SolidLoop::McpToolExecutionService.call(
            mcp_tool: tool, agent: agent, arguments: { "path" => "/" }
          )
        end
      end
    end
    workers.each(&:join)

    # Prove the threads genuinely ran on separate backends (not a false test).
    expect(backends.pop).not_to eq(backends.pop)

    # Exactly one initialize -> exactly one replacement session was minted.
    expect(init_count.value).to eq(1)

    mcp_session.reload
    expect(mcp_session.session_id).to eq("fresh-sid-1")

    two = [ results.pop, results.pop ]
    expect(two.map { |r| r[:success] }).to all(be(true))
    # Both calls ran against the single surviving replacement session.
    expect(two.map { |r| r[:result] }).to all(eq("ok on fresh-sid-1"))
  end
end
