module SolidLoop
  class McpSessionInitializer
    def self.call(loop, agent)
      new(loop, agent).call
    end

    def initialize(loop, agent)
      @loop = loop
      @agent = agent
    end

    def call
      @agent.mcps.each do |mcp_config|
        process_mcp(mcp_config)
      end
    end

    private

    def process_mcp(mcp_config)
      name    = mcp_config[:name].to_s
      url     = mcp_config[:url]
      token   = mcp_config[:api_token] || ENV["MCP_API_TOKEN"]
      session       = @loop.mcp_sessions.find_by(mcp_name: name)
      refresh_needed = @agent.refresh_mcp_tools?
      return if session && !refresh_needed

      client = SolidLoop::McpClient.new(
        url,
        token:             token,
        headers:           mcp_config[:custom_headers] || {},
        initialize_params: mcp_config[:initialize_params] || {},
        stateless:         mcp_config[:stateless] || false
      )

      if session.nil?
        sid     = initialize_session(client, url)
        session = @loop.mcp_sessions.create!(mcp_name: name, session_id: sid)
        refresh_needed = true
      end

      refresh_tools(session, mcp_config, client, url, name) if refresh_needed
    end

    def initialize_session(client, url)
      with_mcp_event("mcp_initialize", client, url, request_fallback: {}) do
        client.initialize_session
      end
    end

    def refresh_tools(session, mcp_config, client, url, name)
      tools = with_mcp_event("mcp_list_tools", client, url, request_fallback: { session_id: session.session_id }) do
        client.list_tools(session.session_id)
      end

      sync_tools(session, mcp_config, tools)
      validate_required_tools(session, mcp_config, tools, name)

      @agent.on_mcp_session_initialized(session) if @agent.respond_to?(:on_mcp_session_initialized)
    end

    def sync_tools(session, mcp_config, tools)
      required_tool_names = mcp_config[:tools]&.map(&:to_s)

      server_tools = tools.filter_map do |t|
        next if required_tool_names && !required_tool_names.include?(t["name"])
        t
      end

      server_names  = server_tools.map { |t| t["name"] }
      existing      = session.mcp_tools.index_by(&:name)

      # Destroy tools no longer returned by the server
      (existing.keys - server_names).each { |n| existing[n].destroy! }

      # Update existing or create new
      server_tools.each do |t|
        attrs = { description: t["description"], input_schema: t["inputSchema"] }
        if existing[t["name"]]
          existing[t["name"]].update!(attrs)
        else
          session.mcp_tools.create!(name: t["name"], **attrs)
        end
      end
    end

    def validate_required_tools(session, mcp_config, tools, name)
      required_tool_names = mcp_config[:tools]&.map(&:to_s)
      return unless required_tool_names&.any?

      missing = required_tool_names - session.mcp_tools.pluck(:name)
      return unless missing.any?

      error_msg = "Stop: Required MCP tools missing for #{name}: #{missing.join(', ')}. " \
                  "Tools returned from server: #{tools.map { |t| t['name'] }.join(', ')}"
      @loop.update!(status: "failed", error_message: error_msg)
      raise error_msg
    end

    def with_mcp_event(event_name, client, url, request_fallback:)
      start_time = Time.current
      yield
    ensure
      record_event(event_name, client, url, start_time, $!, request_fallback)
    end

    def record_event(event_name, client, url, start_time, exception, request_fallback)
      duration = Time.current - start_time
      resp     = client.last_response

      SolidLoop::Event.create!(
        loop_id:       @loop.id,
        eventable:     @loop,
        name:          event_name,
        http_method:   resp&.env&.method.to_s.upcase || "POST",
        url:           resp&.env&.url.to_s || url,
        request_data:  parse_request(resp, request_fallback),
        response_data: parse_response(resp, exception),
        duration:      duration,
        log:           client.wire_log
      )
    end

    def parse_request(resp, fallback)
      return fallback unless resp

      JSON.parse(resp.env.request_body)
    rescue JSON::ParserError
      resp.env.request_body
    end

    def parse_response(resp, exception)
      return { error: exception&.message }.compact unless resp

      return resp.body if resp.body.is_a?(Hash)

      JSON.parse(resp.body)
    rescue JSON::ParserError
      resp.body
    end
  end
end
