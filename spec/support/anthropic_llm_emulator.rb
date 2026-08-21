require "webmock/rspec"

# Emulates Anthropic's Messages API endpoint using WebMock.
# Stubs POST /v1/messages with x-api-key + anthropic-version headers.
# Returns Anthropic-format responses (content blocks, not choices).
# Non-streaming only — Anthropic SSE format differs from OpenAI SSE.
#
# Usage:
#   emulator = AnthropicLlmEmulator.new("https://api.anthropic.com", "my-key")
#   emulator.set_answer(/hello/i, { content: "Hi!", tool_calls: [] })
class AnthropicLlmEmulator
  include WebMock::API

  attr_reader :requests, :last_payload

  def initialize(base_url, api_token)
    @base_url  = base_url.chomp("/")
    @api_token = api_token
    @answers   = []
    @requests  = []
    setup_stub
  end

  # answer_data keys: :content (String), :tool_calls (Array, OpenAI format)
  def set_answer(pattern, answer_data)
    @answers << { pattern: pattern, data: answer_data }
  end

  def prepend_answer(pattern, answer_data)
    @answers.unshift({ pattern: pattern, data: answer_data })
  end

  def clear_answers
    @answers.clear
  end

  private

  def setup_stub
    stub_request(:post, "#{@base_url}/v1/messages")
      .with(headers: { "X-Api-Key" => @api_token, "Anthropic-Version" => "2023-06-01" })
      .to_return(lambda { |request|
        @last_payload = JSON.parse(request.body)
        @requests     << @last_payload

        last_user_content = last_user_text(@last_payload["messages"])

        match_index = @answers.find_index { |a| last_user_content.match?(a[:pattern]) }
        match       = @answers.delete_at(match_index) if match_index

        match ? build_response(match[:data]) : unmatched_response(last_user_content)
      })
  end

  def last_user_text(messages)
    return "" if messages.nil?
    msg = messages.reverse.find { |m| m["role"] == "user" }
    return "" unless msg

    case msg["content"]
    when String then msg["content"]
    when Array
      msg["content"].filter_map do |block|
        case block["type"]
        when "text"        then block["text"]
        when "tool_result" then block["content"].to_s
        end
      end.join("\n")
    else ""
    end
  end

  def build_response(data)
    content_blocks = []
    if data[:reasoning].present?
      # Anthropic issues a signature with every thinking block and verifies it
      # when the block comes back, so the emulator always supplies one.
      content_blocks << {
        "type"      => "thinking",
        "thinking"  => data[:reasoning],
        "signature" => data[:signature] || "sig_#{SecureRandom.hex(4)}"
      }
    end
    content_blocks << { "type" => "text", "text" => data[:content] } if data[:content].present?

    Array(data[:tool_calls]).each do |tc|
      args = tc.dig(:function, :arguments)
      args = args.is_a?(String) ? (JSON.parse(args) rescue {}) : (args || {})
      content_blocks << {
        "type"  => "tool_use",
        "id"    => tc[:id] || "toolu_#{SecureRandom.hex(4)}",
        "name"  => tc.dig(:function, :name),
        "input" => args
      }
    end

    stop_reason = data[:tool_calls].present? ? "tool_use" : "end_turn"

    body = {
      "id"          => "msg_#{SecureRandom.hex(8)}",
      "type"        => "message",
      "role"        => "assistant",
      "model"       => @last_payload["model"],
      "content"     => content_blocks,
      "stop_reason" => stop_reason,
      "usage"       => { "input_tokens" => 10, "output_tokens" => 10 }
    }.to_json

    { status: 200, body: body, headers: { "Content-Type" => "application/json" } }
  end

  def unmatched_response(content)
    body = { error: { type: "invalid_request_error", message: "AnthropicLlmEmulator: no pattern matched for: #{content.to_s.truncate(120)}" } }.to_json
    { status: 400, body: body, headers: { "Content-Type" => "application/json" } }
  end
end
