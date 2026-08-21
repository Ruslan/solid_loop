require "rails_helper"

# The admin list pages are the read model for a benchmark harness: latency,
# liveness and wire outcome have to be legible without opening a row (or psql).
RSpec.describe "SolidLoop admin list pages", type: :request do
  # Counts the SQL a request issues, ignoring schema reflection and transaction
  # control, so an N+1 shows up as "more rows => more queries".
  def count_queries
    count = 0
    counter = lambda do |_name, _start, _finish, _id, payload|
      next if payload[:name].to_s == "SCHEMA" || payload[:cached]
      next if payload[:sql].to_s.match?(/\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i)

      count += 1
    end

    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
    count
  end

  describe "GET /tool_calls" do
    let(:loop_record) { create(:solid_loop_loop, agent_class_name: "TestAgent") }
    let(:message) { create(:solid_loop_message, loop: loop_record, role: "assistant") }

    it "shows how long each call took, so a 0.24s call and a 40s call differ" do
      create(:solid_loop_tool_call, message: message, function_name: "solve_task", duration: 0.24)
      create(:solid_loop_tool_call, message: message, function_name: "fetch_url", duration: 40.0)

      get "/solid_loop/tool_calls"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("0.240s")
      expect(response.body).to include("40.0s")
      # The slow one is called out rather than left to be read off a number.
      expect(response.body).to include("sl-metric--slow")
    end

    it "links each call to its loop so rows can be grouped by run at a glance" do
      create(:solid_loop_tool_call, message: message)

      get "/solid_loop/tool_calls"

      expect(response.body).to include("/solid_loop/loops/#{loop_record.id}")
    end

    it "offers the known functions as a select instead of a free-text guess" do
      session = create(:solid_loop_mcp_session, loop: loop_record)
      create(:solid_loop_mcp_tool, mcp_session: session, name: "fetch_url")
      create(:solid_loop_tool_call, message: message, function_name: "fetch_url")

      get "/solid_loop/tool_calls"

      expect(response.body).to include("<select")
      expect(response.body).to include("<option value=\"fetch_url\">fetch_url</option>")
    end

    it "keeps a filtered function selectable even when no session advertises it" do
      create(:solid_loop_tool_call, message: message, function_name: "retired_tool")

      get "/solid_loop/tool_calls?function_name=retired_tool"

      expect(response.body).to match(/<option[^>]*selected[^>]*value="retired_tool"|<option[^>]*value="retired_tool"[^>]*selected/)
    end

    it "does not issue more queries as more calls are listed" do
      create(:solid_loop_tool_call, message: message)
      get "/solid_loop/tool_calls" # warm up templates / connection

      baseline = count_queries { get "/solid_loop/tool_calls" }

      other_message = create(:solid_loop_message, loop: create(:solid_loop_loop), role: "assistant")
      5.times { create(:solid_loop_tool_call, message: other_message) }

      expect(count_queries { get "/solid_loop/tool_calls" }).to eq(baseline)
    end
  end

  describe "GET /events" do
    let(:loop_record) { create(:solid_loop_loop) }

    it "surfaces the duration and the failure of a timed-out LLM call" do
      create(:solid_loop_event, loop: loop_record, name: "llm_completion", duration: 608.55,
             response_data: { "error" => "Faraday::TimeoutError: Net::ReadTimeout" })

      get "/solid_loop/events"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("10m 9s")
      expect(response.body).to include("sl-metric--slow")
      expect(response.body).to include("ERR")
      expect(response.body).to include("Net::ReadTimeout")
    end

    it "shows a non-2xx HTTP status returned by the provider" do
      create(:solid_loop_event, loop: loop_record, name: "llm_completion", duration: 0.8,
             response_data: { "http_status" => 403, "response_body" => "denied" })

      get "/solid_loop/events"

      expect(response.body).to include("sl-badge--http-error")
      expect(response.body).to include(">403<")
    end

    it "gives the LLM and MCP event families distinct badges" do
      create(:solid_loop_event, loop: loop_record, name: "llm_completion")
      create(:solid_loop_event, loop: loop_record, name: "mcp_tool_call")
      create(:solid_loop_event, loop: loop_record, name: "mcp_initialize")

      get "/solid_loop/events"

      expect(response.body).to include("sl-badge--llm")
      expect(response.body).to include("sl-badge--mcp\"")
      expect(response.body).to include("sl-badge--mcp-meta")
    end

    it "renders without the fat payload columns it does not display" do
      create(:solid_loop_event, loop: loop_record, name: "llm_completion",
             log: "SECRET-WIRE-LOG", request_data: { "prompt" => "SECRET-PROMPT" })

      get "/solid_loop/events"

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("SECRET-WIRE-LOG")
      expect(response.body).not_to include("SECRET-PROMPT")
    end
  end

  describe "GET /loops" do
    it "lists accumulated work, tokens and last activity" do
      create(:solid_loop_loop, status: "running", duration_generation: 5400.0, duration_tools: 200.0,
             tokens_total: 56_626, step_count: 16)

      get "/solid_loop/loops"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Work")
      expect(response.body).to include("1h 33m")     # 5600s of work, not wall clock
      expect(response.body).to include("56,626")
      expect(response.body).to include("Last Activity")
    end

    it "calls out a running loop that has not been touched for a long time" do
      loop_record = create(:solid_loop_loop, status: "running")
      loop_record.update_columns(updated_at: 45.minutes.ago)

      get "/solid_loop/loops"

      expect(response.body).to include("likely stalled")
      expect(response.body).to include("sl-metric--slow")
    end

    it "does not spend a column on a cost that is zero for every row" do
      create(:solid_loop_loop, status: "completed", cost: 0.0)

      get "/solid_loop/loops"

      expect(response.body).not_to include("<th class=\"sl-table__th\">Cost</th>")
      expect(response.body).not_to include("$0.00")
    end

    it "still shows a cost once one is actually incurred" do
      create(:solid_loop_loop, status: "completed", cost: 1.25)

      get "/solid_loop/loops"

      expect(response.body).to include("$1.25")
    end
  end

  describe "GET /mcp_sessions" do
    it "truncates the session id and keeps the full value copyable" do
      session = create(:solid_loop_mcp_session,
                       session_id: "mcp-session-1b8b20a0-10a3-44c7-8fe2-2565a3e70fa8")

      get "/solid_loop/mcp_sessions"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("mcp-session-1b8b20a0…e70fa8")
      expect(response.body).to include("data-clipboard=\"#{session.session_id}\"")
    end

    it "shows the loop and whether the session can still be used" do
      live = create(:solid_loop_mcp_session, loop: create(:solid_loop_loop, status: "running"))
      closed = create(:solid_loop_mcp_session, loop: create(:solid_loop_loop, status: "completed"))
      create(:solid_loop_mcp_tool, mcp_session: live)

      get "/solid_loop/mcp_sessions"

      expect(response.body).to include("/solid_loop/loops/#{live.loop_id}")
      expect(response.body).to include("/solid_loop/loops/#{closed.loop_id}")
      expect(response.body).to include("LIVE")
      expect(response.body).to include("CLOSED")
    end

    it "does not issue more queries as more sessions are listed" do
      create(:solid_loop_mcp_session)
      get "/solid_loop/mcp_sessions" # warm up

      baseline = count_queries { get "/solid_loop/mcp_sessions" }

      3.times { create(:solid_loop_mcp_tool, mcp_session: create(:solid_loop_mcp_session)) }

      expect(count_queries { get "/solid_loop/mcp_sessions" }).to eq(baseline)
    end
  end

  describe "GET /messages" do
    let(:loop_record) { create(:solid_loop_loop) }

    it "filters by role" do
      assistant = create(:solid_loop_message, loop: loop_record, role: "assistant")
      user_message = create(:solid_loop_message, loop: loop_record, role: "user")

      get "/solid_loop/messages?role=assistant"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("/solid_loop/messages/#{assistant.id}")
      expect(response.body).not_to include("/solid_loop/messages/#{user_message.id}")
    end

    it "shows the token total with its in/out split" do
      create(:solid_loop_message, loop: loop_record, role: "assistant",
             tokens_total: 7553, tokens_prompt: 7379, tokens_completion: 174)

      get "/solid_loop/messages"

      expect(response.body).to include("7,553")
      expect(response.body).to include("in 7,379")
      expect(response.body).to include("out 174")
    end

    it "falls back to the in/out sum while a message is still streaming" do
      create(:solid_loop_message, loop: loop_record, role: "assistant",
             tokens_total: 0, tokens_prompt: 0, tokens_completion: 463)

      get "/solid_loop/messages"

      expect(response.body).to include("463")
    end
  end
end
