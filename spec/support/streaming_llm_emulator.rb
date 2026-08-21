require "webmock/rspec"

# Emulates an LLM HTTP endpoint (OpenAI-compatible) using WebMock.
# Matches incoming requests by the last message's content, returns
# pre-configured streaming (SSE) or non-streaming responses.
#
# Usage:
#   emulator = StreamingLlmEmulator.new("http://llm.local", "my-token")
#   emulator.set_answer(/hello/i, { role: "assistant", content: "Hi!" })
class StreamingLlmEmulator
  include WebMock::API

  attr_reader :requests, :last_payload

  def initialize(base_url, api_token)
    @base_url  = base_url.chomp("/")
    @api_token = api_token
    @answers   = []
    @requests  = []
    @forced_error_response = nil
    setup_stub
  end

  # Register a response for requests whose last message content matches +pattern+.
  # +answer_data+ keys: :role, :content, :tool_calls, :reasoning, :reasoning_content
  def set_answer(pattern, answer_data)
    @answers << { pattern: pattern, data: answer_data }
  end

  def prepend_answer(pattern, answer_data)
    @answers.unshift({ pattern: pattern, data: answer_data })
  end

  def clear_answers
    @answers.clear
  end

  # Serve +times+ consecutive error responses before falling back to the normal
  # answer matching. Defaults to one shot; pass a larger count to outlast the
  # adapter's transient-error retries (SolidLoop.config.llm_retries).
  def set_error_response(status, body, times: 1)
    @forced_error_response = { status: status, body: body, times: times }
  end

  # Convenience: configure a standard 4-turn tool-use benchmark flow.
  def set_answers_benchmark(result_text: "I have solved the problem successfully.")
    set_answer(/.*?/m, {
      role: "assistant",
      content: "Let me check the files first.",
      tool_calls: [ {
        id: "call_list_files", type: "function",
        function: { name: "list_files", arguments: "{}" }
      } ]
    })

    set_answer(/2\.csv/m, {
      role: "assistant",
      content: "I see 2.csv. I will get its info.",
      tool_calls: [ {
        id: "call_get_info", type: "function",
        function: { name: "get_file_info", arguments: { path: "2.csv" }.to_json }
      } ]
    })

    set_answer(/Size: 42 bytes/m, {
      role: "assistant",
      content: "I have the info. I will solve the task.",
      tool_calls: [ {
        id: "call_solve_task", type: "function",
        function: { name: "solve_task", arguments: { command: "python script.py" }.to_json }
      } ]
    })

    set_answer(/Task completed successfully/m, {
      role: "assistant",
      content: result_text
    })
  end

  private

  def setup_stub
    stub_request(:post, "#{@base_url}/v1/chat/completions")
      .with(headers: { "Authorization" => "Bearer #{@api_token}" })
      .to_return(lambda { |request|
        @last_payload = JSON.parse(request.body)
        @requests << @last_payload

        if @forced_error_response
          error_response = @forced_error_response
          error_response[:times] -= 1
          @forced_error_response = nil unless error_response[:times].positive?
          return build_error_response(error_response[:status], error_response[:body])
        end

        content = @last_payload["messages"]&.last&.dig("content") || ""

        match_index = @answers.find_index { |a| content.match?(a[:pattern]) }
        match = @answers.delete_at(match_index) if match_index

        match ? build_response(match[:data]) : unmatched_response(content)
      })
  end

  def build_response(data)
    if @last_payload["stream"]
      streaming_response(data)
    else
      json_response(data)
    end
  end

  def streaming_response(data)
    response_usage = data.key?(:usage) ? data[:usage] : { prompt_tokens: 10, completion_tokens: 10, total_tokens: 20, cost: 0.01 }

    choices = data[:choices] || [ {
      index: 0,
      delta: data.except(:choices),
      finish_reason: data[:tool_calls] ? "tool_calls" : "stop"
    } ]

    chunk = {
      id: "chatcmpl-#{SecureRandom.hex(4)}",
      object: "chat.completion.chunk",
      created: Time.now.to_i,
      model: @last_payload["model"],
      choices: choices
    }
    chunk[:usage] = response_usage if response_usage
    chunk[:timings] = data[:timings] if data[:timings]

    {
      status: 200,
      body: "data: #{chunk.to_json}\n\ndata: [DONE]\n\n",
      headers: { "Content-Type" => "text/event-stream", "Transfer-Encoding" => "chunked" }
    }
  end

  def json_response(data)
    response_usage = data.key?(:usage) ? data[:usage] : { prompt_tokens: 10, completion_tokens: 10, total_tokens: 20, cost: 0.01 }

    choices = data[:choices] || [ {
      index: 0,
      message: data.except(:choices),
      finish_reason: data[:tool_calls] ? "tool_calls" : "stop"
    } ]

    body = {
      id: "chatcmpl-#{SecureRandom.hex(4)}",
      object: "chat.completion",
      created: Time.now.to_i,
      model: @last_payload["model"],
      choices: choices
    }
    body[:usage] = response_usage if response_usage
    body[:timings] = data[:timings] if data[:timings]

    { status: 200, body: body.to_json, headers: { "Content-Type" => "application/json" } }
  end

  def unmatched_response(content)
    body = { error: "StreamingLlmEmulator: no pattern matched for: #{content.truncate(120)}" }.to_json
    { status: 404, body: body, headers: { "Content-Type" => "application/json" } }
  end

  def build_error_response(status, body)
    response_body = body.is_a?(String) ? body : body.to_json
    { status: status, body: response_body, headers: { "Content-Type" => "application/json" } }
  end
end
