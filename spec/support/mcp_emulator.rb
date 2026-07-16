require "webmock/rspec"

# Emulates an MCP (Model Context Protocol) HTTP server using WebMock.
# Handles initialize / tools/list / tools/call JSON-RPC methods.
#
# Usage:
#   emulator = McpEmulator.new("http://mcp.local", required_headers: { "X-Workspace-Id" => "uuid" })
#   emulator.set_tool_result("my_tool", "result text")
class McpEmulator
  include WebMock::API

  attr_reader :requests, :initialized_options, :observed_headers

  def initialize(url, tools: [], required_headers: {})
    @url              = url.chomp("/")
    @tools            = tools
    @required_headers = required_headers
    @tool_results     = default_tool_results
    @tool_errors      = {}
    @requests         = []
    @observed_headers = []
    @session_id       = "mcp-session-#{SecureRandom.hex(4)}"
    @expire_session_on_next_tool_call = false
    setup_stub
  end

  def set_tool_result(name, text)
    @tool_results[name] = text
  end

  def set_tool_call_error(name, message, status: 500)
    @tool_errors[name] = { message: message, status: status }
  end

  def expire_session_on_next_tool_call!
    @expire_session_on_next_tool_call = true
  end

  private

  def default_tool_results
    {}
  end

  def setup_stub
    stub_request(:post, /#{Regexp.escape(@url)}/).to_return(lambda { |request|
      payload = JSON.parse(request.body)
      @requests         << payload
      @observed_headers << request.headers
      method  = payload["method"]
      headers = { "Content-Type" => "application/json" }

      missing = missing_required_headers(request)
      if missing.any?
        return {
          status: 400,
          body:   { error: "Missing required headers: #{missing.join(', ')}" }.to_json,
          headers: headers
        }
      end

      case method
      when "initialize" then handle_initialize(payload, headers)
      when "tools/list" then handle_tools_list(payload, request, headers)
      when "tools/call" then handle_tools_call(payload, request, headers)
      else
        { status: 400, body: { error: "Unsupported method: #{method}" }.to_json, headers: headers }
      end
    })
  end

  def missing_required_headers(request)
    @required_headers.reject { |name, value| request.headers[name] == value }.keys
  end

  def handle_initialize(payload, headers)
    options = payload.dig("params", "initializationOptions") || {}
    @initialized_options = options

    {
      status: 200,
      body:   { jsonrpc: "2.0", id: payload["id"], result: { protocolVersion: "2024-11-05" } }.to_json,
      headers: headers.merge("Mcp-Session-Id" => @session_id)
    }
  end

  def handle_tools_list(payload, request, headers)
    return session_error(headers) unless valid_session?(request)

    {
      status: 200,
      body:   { jsonrpc: "2.0", id: payload["id"], result: { tools: @tools } }.to_json,
      headers: headers
    }
  end

  def handle_tools_call(payload, request, headers)
    return session_error(headers) unless valid_session?(request)

    if @expire_session_on_next_tool_call
      @expire_session_on_next_tool_call = false
      @session_id = "mcp-session-#{SecureRandom.hex(4)}"
      return invalid_session_error(request, headers)
    end

    tool_name = payload.dig("params", "name")
    tool_error = @tool_errors[tool_name]
    if tool_error
      return {
        status: tool_error[:status],
        body: { error: tool_error[:message] }.to_json,
        headers: headers
      }
    end

    result    = @tool_results[tool_name]

    unless result
      return { status: 404, body: { error: "Unknown tool: #{tool_name}" }.to_json, headers: headers }
    end

    text = result.is_a?(String) ? result : result.to_json
    {
      status: 200,
      body: {
        jsonrpc: "2.0", id: payload["id"],
        result: { content: [ { type: "text", text: text } ] }
      }.to_json,
      headers: headers
    }
  end

  def valid_session?(request)
    request.headers["Mcp-Session-Id"] == @session_id
  end

  def session_error(headers)
    { status: 400, body: { error: "Missing or invalid Mcp-Session-Id header" }.to_json, headers: headers }
  end

  def invalid_session_error(request, headers)
    {
      status: 401,
      body: { error: "Session #{request.headers['Mcp-Session-Id']} is invalid" }.to_json,
      headers: headers
    }
  end
end
