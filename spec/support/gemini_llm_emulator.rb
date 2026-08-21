require "webmock/rspec"

# Emulates Google Gemini generateContent API endpoint using WebMock.
# URL pattern: {base_url}/v1beta/models/{model}:generateContent?key={api_token}
# No auth headers — Gemini authenticates via ?key= query param.
# Returns Gemini-format responses (candidates/content/parts).
# Non-streaming only.
#
# Usage:
#   emulator = GeminiLlmEmulator.new("https://generativelanguage.googleapis.com", "my-key")
#   emulator.set_answer(/hello/i, { content: "Hi!", tool_calls: [] })
class GeminiLlmEmulator
  include WebMock::API

  attr_reader :requests, :last_payload

  def initialize(base_url, api_token)
    @base_url  = base_url.chomp("/")
    @api_token = api_token
    @answers   = []
    @requests  = []
    setup_stub
  end

  # answer_data keys: :content (String), :tool_calls (Array, OpenAI-style format), :reasoning (String)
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
    url_pattern = /#{Regexp.escape(@base_url)}\/v1beta\/models\/.+:generateContent\?key=#{Regexp.escape(@api_token)}/
    stub_request(:post, url_pattern)
      .to_return(lambda { |request|
        @last_payload = JSON.parse(request.body)
        @requests     << @last_payload

        last_user_content = last_user_text(@last_payload["contents"])

        match_index = @answers.find_index { |a| last_user_content.match?(a[:pattern]) }
        match       = @answers.delete_at(match_index) if match_index

        match ? build_response(match[:data]) : unmatched_response(last_user_content)
      })
  end

  def last_user_text(contents)
    return "" if contents.nil?
    msg = contents.reverse.find { |m| m["role"] == "user" }
    return "" unless msg

    (msg["parts"] || []).filter_map do |part|
      if part["text"].present?
        part["text"]
      elsif part["functionResponse"]
        part.dig("functionResponse", "response", "content").to_s
      end
    end.join("\n")
  end

  # `thought` is a boolean flag on the part; the summary text sits in `text`
  # exactly as an ordinary answer does, and `thoughtSignature` rides on the
  # part. Getting this wrong in the emulator hid a live bug: the dialect read
  # the flag as the reasoning and the thought summary as the answer.
  def build_response(data)
    parts = []
    if data[:reasoning].present?
      thought_part = { "thought" => true, "text" => data[:reasoning] }
      thought_part["thoughtSignature"] = data[:thought_signature] if data[:thought_signature].present?
      parts << thought_part
    end
    parts << { "text" => data[:content] } if data[:content].present?

    Array(data[:tool_calls]).each do |tc|
      args = tc.dig(:function, :arguments)
      args = args.is_a?(String) ? (JSON.parse(args) rescue {}) : (args || {})
      parts << { "functionCall" => { "name" => tc.dig(:function, :name), "args" => args } }
    end

    stop_reason = data[:tool_calls].present? ? "STOP" : "STOP"

    body = {
      "candidates" => [{
        "content"      => { "role" => "model", "parts" => parts },
        "finishReason" => stop_reason,
        "index"        => 0
      }],
      "usageMetadata" => {
        "promptTokenCount"     => 10,
        "candidatesTokenCount" => 10,
        "totalTokenCount"      => 20
      }
    }.to_json

    { status: 200, body: body, headers: { "Content-Type" => "application/json" } }
  end

  def unmatched_response(content)
    body = { error: { code: 400, message: "GeminiLlmEmulator: no pattern matched for: #{content.to_s.truncate(120)}" } }.to_json
    { status: 400, body: body, headers: { "Content-Type" => "application/json" } }
  end
end
