module SolidLoop
  class McpSessionInitializer
    def self.call(loop, agent, execution_token: :any)
      new(loop, agent, execution_token: execution_token).call
    end

    def initialize(loop, agent, execution_token: :any)
      @loop = loop
      @agent = agent
      @execution_token = execution_token
    end

    def call
      @agent.mcps.each do |mcp_config|
        process_mcp(mcp_config)
      end

      validate_tool_name_collisions!
    end

    private

    # Session/tool sync writes are generation-owned: a stale worker (token
    # moved on via pause/stop/resume) must not mutate the loop's MCP state.
    # Network calls cannot run under a row lock, so this is a conditional
    # re-check before each write phase instead.
    def stale_generation?
      return false if @execution_token == :any

      @loop.reload
      !(@loop.running? && @loop.execution_token == @execution_token)
    end

    def process_mcp(mcp_config)
      return if stale_generation?

      name           = mcp_config[:name].to_s
      session        = @loop.mcp_sessions.find_by(mcp_name: name)
      refresh_needed = @agent.refresh_mcp_tools?
      return if session && !refresh_needed

      context = Mcp::CallContext.new(agent: @agent, loop: @loop, principal: @agent.mcp_principal)
      client  = Mcp::ClientFactory.client_for(mcp_config, context: context)
      kind    = Mcp::ClientFactory.transport_kind(mcp_config)

      if session.nil?
        sid = initialize_session(client, mcp_config)
        return if stale_generation?

        session = @loop.mcp_sessions.create!(mcp_name: name, session_id: sid, transport_kind: kind,
                                             metadata: { "capabilities" => client.server_capabilities })
        refresh_needed = true
      elsif session.transport_kind != kind
        # The entry form changed (e.g. url: -> toolset:) — keep the admin UI honest.
        session.update!(transport_kind: kind)
      end

      refresh_tools(session, mcp_config, client, name) if refresh_needed
    end

    def initialize_session(client, mcp_config)
      with_mcp_event("mcp_initialize", client, mcp_config, request_fallback: {}) do
        client.initialize_session
      end
    end

    def refresh_tools(session, mcp_config, client, name)
      tools = with_mcp_event("mcp_list_tools", client, mcp_config, request_fallback: { session_id: session.session_id }) do
        client.list_tools(session.session_id)
      end

      return if stale_generation?

      sync_tools(session, mcp_config, tools)
      validate_required_tools(session, mcp_config, tools, name)
      discover_prompts_and_resources(session, mcp_config, client)

      @agent.on_mcp_session_initialized(session) if @agent.respond_to?(:on_mcp_session_initialized)
    end

    # Snapshots prompts/resources lists into session metadata for the admin UI
    # when the server advertises those capabilities. Best-effort: a failing
    # prompts/resources endpoint must not take tool availability down with it
    # (the attempt still leaves an Event behind).
    def discover_prompts_and_resources(session, mcp_config, client)
      capabilities = session.metadata&.fetch("capabilities", {}) || {}
      discovered   = {}

      { "prompts" => :list_prompts, "resources" => :list_resources }.each do |capability, list_method|
        next unless capabilities.key?(capability)

        begin
          discovered[capability] = with_mcp_event("mcp_#{list_method}", client, mcp_config,
                                                  request_fallback: { session_id: session.session_id }) do
            client.public_send(list_method, session.session_id)
          end
        rescue SolidLoop::McpError
          nil
        end
      end

      return if stale_generation?

      session.update!(metadata: (session.metadata || {}).merge(discovered)) if discovered.any?
    end

    def sync_tools(session, mcp_config, tools)
      whitelist = mcp_config[:tools]&.map(&:to_s)

      server_tools = tools.filter_map do |t|
        next if whitelist && !whitelist.include?(t["name"])
        t
      end

      # Tools are advertised to the LLM under their prefixed name; the prefix
      # is stripped again before tools/call reaches the server.
      advertised = server_tools.index_by { |t| advertised_name(t["name"], mcp_config) }
      existing   = session.mcp_tools.index_by(&:name)

      # Destroy tools no longer returned by the server
      (existing.keys - advertised.keys).each { |n| existing[n].destroy! }

      # Update existing or create new
      advertised.each do |adv_name, t|
        attrs = { description: t["description"], input_schema: t["inputSchema"] }
        if existing[adv_name]
          existing[adv_name].update!(attrs)
        else
          session.mcp_tools.create!(name: adv_name, **attrs)
        end
      end
    end

    def validate_required_tools(session, mcp_config, tools, name)
      required = (mcp_config[:required_tools] || mcp_config[:tools])&.map(&:to_s)
      return unless required&.any?

      synced  = session.mcp_tools.pluck(:name)
      missing = required.reject { |n| synced.include?(advertised_name(n, mcp_config)) }
      return unless missing.any?

      error_msg = "Stop: Required MCP tools missing for #{name}: #{missing.join(', ')}. " \
                  "Tools returned from server: #{tools.map { |t| t['name'] }.join(', ')}"
      fail_loop(error_msg)
      raise error_msg
    end

    def validate_tool_name_collisions!
      pairs = @loop.mcp_tools.joins(:mcp_session)
                   .pluck("solid_loop_mcp_tools.name", "solid_loop_mcp_sessions.mcp_name")
      collisions = pairs.group_by(&:first).select { |_, rows| rows.size > 1 }
      return if collisions.empty?

      details = collisions.map { |tool, rows| "'#{tool}' (servers: #{rows.map(&:last).sort.join(', ')})" }
      error_msg = "Stop: MCP tool name collision across servers: #{details.join('; ')}. " \
                  "Add prefix: to one of the servers to disambiguate."
      fail_loop(error_msg)
      raise SolidLoop::McpError, error_msg
    end

    def advertised_name(tool_name, mcp_config)
      prefix = mcp_config[:prefix]
      prefix ? "#{prefix}__#{tool_name}" : tool_name
    end

    def fail_loop(error_msg)
      error_msg = SolidLoop::Redaction.redact_credentials(error_msg)
      # Cleanup 4 — every non-`running` target must clear the LLM lease
      # (lease_expires_at) so the DB CHECK holds and the reaper doesn't re-select
      # a terminal row. Failing during MCP init happens while the loop is still
      # `running` + leased, so NULL the lease with the transition.
      @loop.transition_status(
        from: SolidLoop::Loop::ACTIVE_STATUSES,
        to: :failed,
        expected_execution_token: @execution_token,
        error_message: error_msg,
        execution_token: nil,
        lease_expires_at: nil
      )
    end

    def with_mcp_event(event_name, client, mcp_config, request_fallback:)
      start_time = Time.current
      yield
    ensure
      record_event(event_name, client, mcp_config, start_time, $!, request_fallback)
    end

    def record_event(event_name, client, mcp_config, start_time, exception, request_fallback)
      duration = Time.current - start_time
      result   = client.last_result

      SolidLoop::Event.create!(
        loop_id:       @loop.id,
        eventable:     @loop,
        name:          event_name,
        http_method:   "POST",
        url:           mcp_config[:url] || "mcp://#{mcp_config[:name]}",
        request_data:  result ? result.raw_request : request_fallback,
        response_data: result ? result.raw_response || {} : { error: exception&.message }.compact,
        duration:      duration,
        log:           client.wire_log
      )
    end
  end
end
