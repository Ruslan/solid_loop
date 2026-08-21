module SolidLoop
  # Presentation of the numbers the admin list pages are actually read FOR:
  # how long something took, when it last did anything, and whether the wire
  # call succeeded. Kept out of ApplicationHelper (money / failure classification
  # / subject linking) because these are list-table formatters with their own
  # thresholds, and the thresholds are the interesting part.
  module MetricsHelper
    # ---- Durations ---------------------------------------------------------
    # One duration formatter for every list page, so 0.24s and 40s are visibly
    # different at a glance and a 10-minute call never reads as "600.0".
    #
    #   0.004 -> "0.004s"    12.42  -> "12.4s"
    #   0.24  -> "0.240s"    608.55 -> "10m 9s"
    #   2.98  -> "2.98s"     5400   -> "1h 30m"
    #
    # `0` (and nil) render as "—": every duration column in the schema defaults
    # to 0.0, so a zero is far more likely to mean "never recorded" than "took
    # no time at all", and printing "0.00s" for it invents a measurement.
    def sl_duration(seconds, blank: "—")
      return blank if seconds.nil?

      value = seconds.to_f
      return blank if value <= 0

      case value
      when 0...1     then format("%.3fs", value)
      when 1...10    then format("%.2fs", value)
      when 10...60   then format("%.1fs", value)
      when 60...3600 then "#{(value / 60).floor}m #{(value % 60).round}s"
      else                "#{(value / 3600).floor}h #{((value % 3600) / 60).round}m"
      end
    end

    # Slowness is relative to what the call IS. A local LLM completion routinely
    # runs for a minute and that is normal; an MCP tool call that takes a minute
    # is pathological. Colouring both against one absolute threshold would paint
    # the whole Events page red and make the outliers — the 608s read timeout
    # that had to be found by hand in psql — invisible again.
    SL_DURATION_SCALES = {
      llm: { warn: 60.0, slow: 300.0 },
      tool: { warn: 5.0, slow: 30.0 }
    }.freeze

    def sl_duration_severity(seconds, scale: :tool)
      value = seconds.to_f
      thresholds = SL_DURATION_SCALES.fetch(scale, SL_DURATION_SCALES[:tool])

      return :slow if value >= thresholds[:slow]
      return :warn if value >= thresholds[:warn]

      nil
    end

    # A formatted, severity-coloured duration cell.
    def sl_duration_cell(seconds, scale: :tool, blank: "—")
      text = sl_duration(seconds, blank: blank)
      return tag.span(text, class: "sl-metric sl-metric--blank") if text == blank

      severity = sl_duration_severity(seconds, scale: scale)
      classes = [ "sl-metric" ]
      classes << "sl-metric--#{severity}" if severity

      tag.span(text, class: classes.join(" "), title: "#{format('%.3f', seconds.to_f)}s")
    end

    # ---- Event families ----------------------------------------------------
    # Every event used to wear the same blue badge, so an LLM completion and an
    # MCP handshake were indistinguishable while scanning. Group by protocol
    # family instead: LLM traffic, MCP tool invocations, and the MCP lifecycle
    # chatter (initialize / list_tools / list_prompts / list_resources) that is
    # noise most of the time.
    def sl_event_family(name)
      case name.to_s
      when /\Allm/       then :llm
      when "mcp_tool_call" then :mcp
      when /\Amcp/       then :mcp_meta
      else :other
      end
    end

    def sl_event_badge_class(name)
      case sl_event_family(name)
      when :llm      then "sl-badge--llm"
      when :mcp      then "sl-badge--mcp"
      when :mcp_meta then "sl-badge--mcp-meta"
      else "sl-badge--processing"
      end
    end

    # The duration scale an event should be judged on (see SL_DURATION_SCALES).
    def sl_event_duration_scale(name)
      sl_event_family(name) == :llm ? :llm : :tool
    end

    # ---- Event status ------------------------------------------------------
    # There is no `status` column: an event's outcome is buried in
    # `response_data`, whose shape depends on which middleware wrote it.
    #
    #   * a failing HTTP response  -> { http_status:, response_headers:, response_body: }
    #   * a raised/transport error -> { error: "Faraday::TimeoutError: ..." }
    #   * a JSON-RPC envelope      -> { jsonrpc:, result: } or { error: { code:, message: } }
    #   * an MCP tool-level failure -> { result: { isError: true, ... } }
    #   * a plain OK completion    -> the parsed provider body (no status at all)
    #
    # Returns { label:, kind:, title: } where `kind` is :ok, :warn, :error or
    # :unknown. A 2xx envelope carrying an `isError` tool result is :warn, not
    # :error — the transport worked, the tool did not.
    def sl_event_status(event)
      data = event.response_data.presence || {}
      data = {} unless data.is_a?(Hash)

      http_status = data["http_status"] || data[:http_status]
      error = data["error"] || data[:error]

      if http_status.present?
        code = http_status.to_i
        { label: code.to_s, kind: code.between?(200, 299) ? :ok : :error, title: error.presence || "HTTP #{code}" }
      elsif error.present?
        { label: "ERR", kind: :error, title: sl_event_error_text(error) }
      elsif sl_event_tool_error?(data)
        { label: "TOOL ERR", kind: :warn, title: "200 — the call succeeded but the tool reported isError" }
      elsif data.any?
        { label: "200", kind: :ok, title: nil }
      else
        { label: "—", kind: :unknown, title: "No response recorded" }
      end
    end

    def sl_event_status_badge(event)
      status = sl_event_status(event)
      if status[:kind] == :unknown
        # No response was ever written back onto the event — either it is still
        # in flight, or the process died before finalizing it. Both are worth
        # seeing, and neither is a status code.
        return tag.span(status[:label], class: "sl-metric sl-metric--blank", title: status[:title])
      end

      tag.span(status[:label],
               class: "sl-badge sl-badge--http-#{status[:kind]}",
               title: status[:title])
    end

    # ---- Recency -----------------------------------------------------------
    # Compact "how long ago", because on a list page the question is never the
    # wall-clock timestamp, it is "is this thing still moving".
    def sl_time_ago(time)
      return "—" if time.blank?

      seconds = (Time.current - time).to_f
      return "just now" if seconds < 10

      case seconds
      when 10...60      then "#{seconds.round}s ago"
      when 60...3600    then "#{(seconds / 60).floor}m ago"
      when 3600...86400 then "#{(seconds / 3600).floor}h ago"
      else "#{(seconds / 86400).floor}d ago"
      end
    end

    # An idle ACTIVE loop is the whole point of the Last Activity column: a
    # `running` loop whose row has not been written for minutes is not working,
    # it is hung. Terminal loops are supposed to be idle, so they are never
    # flagged.
    SL_IDLE_WARN_SECONDS = 5 * 60
    SL_IDLE_STALLED_SECONDS = 15 * 60

    def sl_idle_severity(loop, at: nil)
      return nil unless SolidLoop::Loop::ACTIVE_STATUSES.include?(loop.status)

      timestamp = at || loop.updated_at
      return nil if timestamp.blank?

      idle = (Time.current - timestamp).to_f
      return :slow if idle >= SL_IDLE_STALLED_SECONDS
      return :warn if idle >= SL_IDLE_WARN_SECONDS

      nil
    end

    # ---- Tokens ------------------------------------------------------------
    def sl_tokens(count, blank: "—")
      value = count.to_i
      return blank if value.zero?

      number_with_delimiter(value)
    end

    # ---- Identifiers -------------------------------------------------------
    # A 48-character MCP session id used to eat half the table. Show enough of
    # it to recognise and to match against a server log, keep the whole thing
    # one click away.
    def sl_truncated_id(value, head: 20, tail: 6)
      value = value.to_s
      return "—" if value.empty?
      return value if value.length <= head + tail + 1

      "#{value[0, head]}…#{value[-tail, tail]}"
    end

    # Truncated id + a copy button. `navigator.clipboard` needs a secure
    # context; the fallback keeps the full value selectable via the title
    # attribute and a text selection on click.
    def sl_copyable_id(value)
      value = value.to_s
      return tag.span("—", class: "sl-metric sl-metric--blank") if value.empty?

      tag.span(class: "sl-copyable") do
        concat tag.code(sl_truncated_id(value), class: "sl-copyable__text", title: value)
        concat tag.button("Copy",
                          type: "button",
                          class: "sl-btn sl-btn--small sl-copyable__btn",
                          data: { clipboard: value },
                          onclick: "navigator.clipboard && navigator.clipboard.writeText(this.dataset.clipboard);" \
                                   "var b=this;b.textContent='Copied';setTimeout(function(){b.textContent='Copy'},1200);")
      end
    end

    private

    def sl_event_error_text(error)
      text = error.is_a?(Hash) ? (error["message"] || error[:message] || error.to_json) : error.to_s
      text.length > 300 ? "#{text[0, 299]}…" : text
    end

    def sl_event_tool_error?(data)
      result = data["result"] || data[:result]
      return false unless result.is_a?(Hash)

      result["isError"] == true || result[:isError] == true
    end
  end
end
