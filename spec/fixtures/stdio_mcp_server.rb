#!/usr/bin/env ruby
# Minimal MCP stdio server used by the StdioTransport specs.
# Lives outside spec/support so the rails_helper glob never requires it.
#
# Modes (first argv):
#   (none)    — well-behaved server with `echo` and `probe` tools
#   --exit    — exit immediately without responding
#   --hang    — read requests but never respond
#   --deaf    — never read stdin (for write-timeout tests)
#   --chatty  — write non-protocol lines (plain text and non-Hash JSON)
#               to stdout before each response
require "json"

STDOUT.sync = true
mode = ARGV.first

exit 1 if mode == "--exit"
sleep 60 if mode == "--deaf"

TOOLS = [
  {
    "name" => "echo",
    "description" => "Echoes text back",
    "inputSchema" => { "type" => "object", "properties" => { "text" => { "type" => "string" } } }
  },
  {
    "name" => "probe",
    "description" => "Reports the STDIO_PROBE env var and the working directory",
    "inputSchema" => { "type" => "object" }
  }
].freeze

def reply(id, result: nil, error: nil)
  message = { "jsonrpc" => "2.0", "id" => id }
  message["result"] = result if result
  message["error"] = error if error
  STDOUT.puts(JSON.generate(message))
end

def text_result(text)
  { "content" => [ { "type" => "text", "text" => text } ] }
end

while (line = STDIN.gets)
  begin
    msg = JSON.parse(line)
  rescue JSON::ParserError
    next
  end
  next if msg["id"].nil? # notification

  STDERR.puts("handling #{msg['method']}")
  next if mode == "--hang"

  if mode == "--chatty"
    STDOUT.puts("starting up...") # not JSON at all
    STDOUT.puts("42")             # valid JSON, but not a JSON-RPC message object
  end

  case msg["method"]
  when "initialize"
    reply(msg["id"], result: {
      "protocolVersion" => "2024-11-05",
      "capabilities"    => { "tools" => {} },
      "serverInfo"      => { "name" => "stdio-fixture" }
    })
  when "tools/list"
    reply(msg["id"], result: { "tools" => TOOLS })
  when "tools/call"
    case msg.dig("params", "name")
    when "echo"
      reply(msg["id"], result: text_result(msg.dig("params", "arguments", "text").to_s))
    when "probe"
      reply(msg["id"], result: text_result("#{ENV['STDIO_PROBE']}|#{Dir.pwd}"))
    else
      reply(msg["id"], error: { "code" => -32602, "message" => "Unknown tool: #{msg.dig('params', 'name')}" })
    end
  else
    reply(msg["id"], error: { "code" => -32601, "message" => "Method not found: #{msg['method']}" })
  end
end
