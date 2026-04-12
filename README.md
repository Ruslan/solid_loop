# SolidLoop

Infrastructure layer for running autonomous AI agents as long-lived Rails background processes. Built on `ActiveJob` + `PostgreSQL` with a Rack-style middleware architecture and Model Context Protocol (MCP) tool support.

Each agent turn (LLM call or tool execution) is a discrete background job. State lives in the database — not in memory. Crash the process, restart it, the agent continues from where it stopped.

## Installation

Add to your Gemfile:

```ruby
gem "solid_loop", github: "ruslan/solid_loop", tag: "v0.0.1"
```

Then run:

```bash
bundle install
bin/rails solid_loop:install:migrations
bin/rails db:migrate
```

Requires Rails >= 8.1.1, `faraday`, and `event_stream_parser`.

## Usage

Define an agent class inheriting from `SolidLoop::Base`:

```ruby
class MyAgent < SolidLoop::Base
  def system_prompt
    "You are a helpful assistant."
  end

  def llm_provider
    {
      base_url: "https://api.openai.com/v1",
      api_token: ENV["OPENAI_API_KEY"],
      model: "gpt-4o",         # used in the JSON payload (all dialects)
      # llm_model_name: "...", # used for URL construction in the Gemini dialect
      read_timeout: 120
    }
  end
end
```

Start a loop (creates DB records and enqueues `LlmCompletionJob`):

```ruby
loop_record = MyAgent.start!(
  subject: current_user,
  message: "Analyze the latest portfolio performance."
)
```

Pause and resume:

```ruby
agent = MyAgent.new(loop_record)
agent.pause!
agent.resume!
```

Loop status lifecycle: `init` → `queued` → `running` → `completed` / `failed` / `paused`.

## Streaming

Each agent controls streaming via the `streaming?` method. This is a conscious architectural decision, not a default setting.

```ruby
class MyAgent
  def streaming?
    true  # or false
  end
end
```

### When to enable streaming (`true`)

| Scenario | Reason |
|----------|--------|
| Chat UI with live user | User sees tokens appear instantly instead of waiting 5-30s |
| Long generations (>5s) with a frontend | Without streaming the UI appears frozen |
| Cancellation support | `CancellationError` only works mid-stream |
| Real-time agent progress monitoring | Observe what the agent is "thinking" as it happens |

### When to disable streaming (`false`)

| Scenario | Reason |
|----------|--------|
| Background agents with no UI | No one is watching — streaming adds complexity for no gain |
| Short responses (<2s) | Latency difference is imperceptible |
| Batch processing (many documents) | You need throughput, not perceived latency |
| Structured output / JSON mode | Easier to parse a complete response than partial chunks |
| Cron agents, ETL, code review workers | No live user — streaming is pointless overhead |

**Rule of thumb:** if a human is watching a screen waiting for the response, use streaming. If it's a background job with no UI, don't.

## Read Timeout

`read_timeout` controls how long to wait for data from the LLM before aborting. It is set per-agent via `llm_provider` and defaults to 10 minutes.

```ruby
def llm_provider
  {
    base_url: "...",
    api_token: "...",
    model: "...",
    read_timeout: 300  # seconds
  }
end
```

**How it works:** the timeout counts silence between consecutive reads from the socket — not total request duration. During streaming, each incoming token resets the timer. The dangerous window is **prefill** (before the first token), when the model is silent.

### Choosing the right value

| Scenario | Recommended |
|----------|-------------|
| Cloud provider (OpenAI, Gemini, etc.) with streaming | `60–120s` — prefill is fast, network is reliable |
| Cloud provider without streaming | `120–300s` — full response must arrive in one read |
| Local model with streaming | `600–1800s` — prefill on CPU can take minutes |
| Local model without streaming | `3600s` or more — entire generation (prefill + decode) must complete before the first byte arrives |

**Rule of thumb:** with streaming enabled, set the timeout to cover your worst-case prefill time. Without streaming, it must cover the entire generation — for a large local model producing thousands of tokens on CPU, that can be hours.

## License
The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
