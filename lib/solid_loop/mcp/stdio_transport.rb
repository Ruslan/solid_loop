require "open3"
require "io/wait"

module SolidLoop
  module Mcp
    # Child-process MCP server over stdin/stdout — restricted contract.
    #
    # SolidLoop executes each tool call in an independent job (any worker, any
    # machine), so no process could own a long-lived child across rounds.
    # Therefore the lifecycle is spawn-per-call: spawn -> `initialize`
    # handshake -> request -> graceful shutdown (kill on timeout), all inside
    # one `deliver`. Stateless servers only: the session id is synthetic and
    # implies no server-side continuity; stateful stdio servers (a running
    # shell, a browser session, a REPL sandbox) are unsupported — their
    # in-memory state would be lost at every job boundary. This is a deliberate
    # consequence of the durable-async core, not a transport bug.
    #
    # Options: command: (argv array, never a shell string), env:, cwd:,
    # timeout: (per call, includes spawn+handshake). stderr is captured into
    # the wire log. Spawn+handshake is typically 50-500 ms for Node/Python
    # servers — prefer HTTP or a toolset for hot paths.
    class StdioTransport
      include Transport

      # Mutex-guarded string buffer: the stderr drain thread and the stdout
      # reader append concurrently (safe under the GVL, undefined elsewhere).
      class Diagnostics
        def initialize
          @mutex = Mutex.new
          @buffer = +""
        end

        def <<(text)
          @mutex.synchronize { @buffer << text }
          self
        end

        def to_s
          @mutex.synchronize { @buffer.dup }
        end
      end

      def initialize(command:, env: {}, cwd: nil, timeout: 30)
        unless command.is_a?(Array) && command.any? && command.all?(String)
          raise ArgumentError, "command: must be a non-empty argv Array of Strings (never a shell string)"
        end

        @command = command
        @env = env.transform_keys(&:to_s).transform_values(&:to_s)
        @cwd = cwd
        @timeout = timeout
      end

      def deliver(payload, session_id: nil, context: nil)
        request     = JSON.parse(JSON.generate(payload))
        deadline    = now + @timeout
        diagnostics = Diagnostics.new

        body = with_server(deadline, diagnostics) do |stdin, stdout|
          handshake(stdin, stdout, deadline, diagnostics) unless request["method"] == "initialize"
          write_message(stdin, request, deadline, diagnostics)
          read_response(stdout, request["id"], deadline, diagnostics)
        end

        Result.new(
          body:         body,
          session_id:   nil, # stateless-only: no server-side continuity between calls
          raw_request:  payload,
          raw_response: body,
          status:       200,
          stderr:       diagnostics.to_s.strip.presence
        )
      end

      private

      def with_server(deadline, diagnostics)
        stdin, stdout, stderr, wait_thr = spawn_server

        drain = Thread.new do
          stderr.each_line { |line| diagnostics << line }
        rescue IOError
          nil
        end

        begin
          result = yield(stdin, stdout)
          safe_close(stdin)
          wait_thr.join(remaining(deadline).clamp(0, 0.5))
          result
        ensure
          terminate(wait_thr)
          drain.join(0.5)
          [ stdin, stdout, stderr ].each { |io| safe_close(io) }
        end
      end

      def spawn_server
        options = @cwd ? { chdir: @cwd } : {}
        Open3.popen3(@env, *@command, **options)
      rescue SystemCallError => e
        raise SolidLoop::McpError, "MCP stdio transport failed to spawn #{@command.first.inspect}: #{e.message}"
      end

      def handshake(stdin, stdout, deadline, diagnostics)
        init = {
          "jsonrpc" => "2.0",
          "id"      => "init-#{SecureRandom.uuid}",
          "method"  => "initialize",
          "params"  => {
            "protocolVersion" => "2024-11-05",
            "capabilities"    => {},
            "clientInfo"      => { "name" => "solid_loop", "version" => SolidLoop::VERSION }
          }
        }

        write_message(stdin, init, deadline, diagnostics)
        response = read_response(stdout, init["id"], deadline, diagnostics)
        if response["error"]
          raise transport_error("MCP stdio initialize handshake failed: #{response['error']}", diagnostics)
        end

        write_message(stdin, { "jsonrpc" => "2.0", "method" => "notifications/initialized" }, deadline, diagnostics)
      end

      # Non-blocking writes under the same per-call deadline as reads: a child
      # that never drains its stdin must not hang the job past `timeout:`.
      def write_message(stdin, message, deadline, diagnostics)
        data = JSON.generate(message) + "\n"

        until data.empty?
          wait = remaining(deadline)
          raise timeout_error(diagnostics) if wait <= 0 || !stdin.wait_writable(wait)

          begin
            written = stdin.write_nonblock(data)
            data = data.byteslice(written..)
          rescue IO::WaitWritable
            next
          rescue Errno::EPIPE, IOError
            raise transport_error("MCP stdio server closed its stdin before the request could be written", diagnostics)
          end
        end
      end

      def read_response(stdout, id, deadline, diagnostics)
        buffer = +""

        loop do
          while (line = buffer.slice!(/\A[^\n]*\n/))
            message = parse_line(line, diagnostics)
            next unless message
            return message if message["id"] == id
            # Notifications and non-matching messages are skipped: the
            # restricted contract serves exactly one request per process.
          end

          wait = remaining(deadline)
          raise timeout_error(diagnostics) if wait <= 0 || !stdout.wait_readable(wait)

          begin
            buffer << stdout.readpartial(64 * 1024)
          rescue EOFError
            raise transport_error("MCP stdio server exited before responding", diagnostics)
          end
        end
      end

      # stdout is protocol-only per the MCP spec; anything that is not a
      # JSON-RPC message object is kept as a diagnostic instead of failing
      # the call.
      def parse_line(line, diagnostics)
        message = JSON.parse(line)
        return message if message.is_a?(Hash)

        diagnostics << "[stdout] #{line}"
        nil
      rescue JSON::ParserError
        diagnostics << "[stdout] #{line}"
        nil
      end

      def terminate(wait_thr)
        return unless wait_thr.alive?

        kill("TERM", wait_thr)
        return if wait_thr.join(0.5)

        kill("KILL", wait_thr)
        wait_thr.join(0.5)
      end

      def kill(signal, wait_thr)
        Process.kill(signal, wait_thr.pid)
      rescue Errno::ESRCH
        nil
      end

      def safe_close(io)
        io.close unless io.closed?
      rescue IOError
        nil
      end

      def timeout_error(diagnostics)
        transport_error("MCP stdio call timed out after #{@timeout}s", diagnostics)
      end

      def transport_error(message, diagnostics)
        excerpt = diagnostics.to_s.strip
        message += " (stderr: #{excerpt.byteslice(0, 2000)})" if excerpt.present?
        SolidLoop::McpError.new(message)
      end

      def remaining(deadline)
        deadline - now
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
