# frozen_string_literal: true

require "socket"
require "json"

module DebugMcp
  # Client for the debug gem's DAP (Debug Adapter Protocol) interface.
  #
  # The debug gem serves DAP over the same UNIX domain socket / TCP port as
  # the console UI protocol: when the first bytes a client sends are a
  # Content-Length framed JSON message, the server switches to DAP mode.
  # So the target process is started exactly as before (rdbg --open), only
  # the client side speaks a different protocol.
  #
  # Communication model: strictly synchronous request/response with event
  # buffering. Every request blocks until the response with the matching
  # request_seq arrives. Events (stopped, output, terminated, exited) that
  # arrive in between are buffered and consumed through wait_for_stopped /
  # take_output. This mirrors DebugClient's mutex-serialized design and
  # avoids a dedicated reader thread.
  class DapClient
    DEFAULT_TIMEOUT = 15
    CONTINUE_TIMEOUT = 30
    # How long connect waits for the initial stopped event (sent when the
    # debuggee is suspended at load, the rdbg --open case) before falling
    # back to an explicit pause request.
    INITIAL_STOP_WAIT = 1.5
    # An interrupt_check block passed to wait_for_stopped is polled at
    # this interval.
    INTERRUPT_POLL_INTERVAL = 0.5
    READ_CHUNK = 64 * 1024

    attr_reader :capabilities, :thread_id, :exit_code
    attr_accessor :pid

    def initialize
      @socket = nil
      @rbuf = +"".b
      @seq = 0
      @connected = false
      @stopped = false
      @terminated = false
      @exit_code = nil
      @pid = nil
      @thread_id = nil
      @stopped_events = []
      @output_buffer = []
      @current_frame_id = nil
      @capabilities = {}
      @multi_stop_thread_ids = nil
      @mutex = Mutex.new
    end

    def connected?
      @connected && @socket && !@socket.closed?
    end

    def stopped?
      @stopped
    end

    def terminated?
      @terminated
    end

    # True when multiple threads hit breakpoints in the same suspend window.
    # The debug gem's DAP session cannot serve frame-dependent requests in
    # this state (its session thread wedges processing the queued suspends),
    # so frame/eval operations fail fast instead of timing out. The state is
    # unrecoverable for this connection — only detach/disconnect helps.
    def degraded?
      !!@multi_stop_thread_ids
    end

    def degraded_error_message
      ids = (@multi_stop_thread_ids || []).join(", ")
      "#{@multi_stop_thread_ids&.size || 2} threads are stopped simultaneously (thread ids: #{ids}). " \
      "The debug gem's DAP session cannot inspect frames or evaluate code in this state. " \
      "Still available: run_debug_command (e.g. 'info threads'), remove_breakpoint, " \
      "continue_execution, disconnect. To debug this code path without simultaneous stops, " \
      "set the breakpoint with one_shot: true or a condition that matches a single thread, then re-run."
    end

    # Connect to a debug gem socket and perform the DAP handshake
    # (initialize -> attach -> configurationDone).
    #
    # A debuggee suspended at load (rdbg --open) announces itself with a
    # stopped event right after configurationDone. An already-running
    # process (e.g. a Rails server) does not; when pause: true (default),
    # an explicit pause request is sent so the session ends up stopped,
    # matching DebugClient#connect semantics.
    #
    # Returns { success: true, stopped: <stopped event body or nil> }.
    def connect(path: nil, host: nil, port: nil, localfs: nil, pause: true,
                timeout: DEFAULT_TIMEOUT, initial_stop_wait: INITIAL_STOP_WAIT)
      disconnect if connected?

      @mutex.synchronize do
        if path
          @socket = Socket.unix(path)
        elsif port
          @socket = Socket.tcp(host || "localhost", port.to_i)
        else
          raise ArgumentError, "path: or port: is required"
        end
        # Local processes are the common case even over TCP (run_script uses
        # TCP for its own spawns); Docker/remote callers pass localfs: false.
        # Without localfs the debug gem cannot resolve breakpoint source paths.
        localfs = true if localfs.nil?

        @capabilities = send_request("initialize", {
          clientID: "debug-mcp",
          clientName: "debug-mcp",
          adapterID: "rdbg",
          linesStartAt1: true,
          columnsStartAt1: true,
          pathFormat: "path",
          locale: "en-US",
        }, timeout: timeout)

        send_request("attach", { localfs: localfs }, timeout: timeout)
        send_request("configurationDone", nil, timeout: timeout)
        @connected = true

        stopped = wait_for_stopped_locked(timeout: initial_stop_wait)
        if stopped[:type] != :stopped && stopped[:type] != :terminated && pause
          send_request("pause", nil, timeout: timeout)
          stopped = wait_for_stopped_locked(timeout: timeout)
        end

        { success: true, stopped: stopped[:type] == :stopped ? stopped[:body] : nil }
      end
    rescue Errno::ECONNREFUSED => e
      abort_connection
      raise ConnectionError, "Connection refused: #{e.message}. " \
                             "Ensure the debug process is running with 'rdbg --open'."
    rescue Errno::ENOENT => e
      abort_connection
      raise ConnectionError, "Socket not found: #{e.message}. " \
                             "The debug process may have exited. Use 'list_debug_sessions' to check."
    rescue DebugMcp::TimeoutError => e
      abort_connection
      raise ConnectionError, "DAP handshake timed out: #{e.message}\n" \
                             "Possible causes:\n" \
                             "  - Another debugger client is already connected " \
                             "(only one client allowed at a time)\n" \
                             "  - The target process is blocked and cannot respond"
    rescue DebugMcp::Error
      raise
    rescue StandardError => e
      abort_connection
      raise ConnectionError, "Connection failed: #{e.class}: #{e.message}"
    end

    # Send disconnect (which makes the debug gem resume the debuggee) and
    # close the socket. Safe to call in any state.
    def disconnect(terminate: false)
      if connected?
        begin
          request("disconnect", { terminateDebuggee: terminate }, timeout: 3)
        rescue DebugMcp::Error
          # Best-effort: the socket is closed below either way.
        end
      end
      abort_connection
      true
    end

    # Low-level escape hatch: send an arbitrary DAP request and return the
    # response body. Raises SessionError when the response reports failure.
    def request(command, arguments = nil, timeout: DEFAULT_TIMEOUT, abort_when_degraded: false)
      ensure_connected!
      @mutex.synchronize { send_request(command, arguments, timeout: timeout, abort_when_degraded: abort_when_degraded) }
    end

    # Fire-and-forget request write WITHOUT taking the mutex or reading the
    # response. Only for shutdown paths that may run in signal trap context,
    # where Mutex#synchronize raises ThreadError. Never raises.
    def write_request_raw(command, arguments = nil)
      return unless @socket && !@socket.closed?

      seq = (@seq += 1)
      msg = { seq: seq, type: "request", command: command }
      msg[:arguments] = arguments unless arguments.nil?
      json = JSON.generate(msg)
      @socket.write("Content-Length: #{json.bytesize}\r\n\r\n#{json}".b)
      @socket.flush
    rescue StandardError
      # Best-effort by design
    end

    # Close the socket without any protocol exchange. Safe in any state.
    def hard_close
      abort_connection
    end

    # Evaluate a Ruby expression in the context of a stack frame.
    # DAP evaluation requires a frameId that is only issued via stackTrace,
    # so when frame_id is omitted the current thread's top frame is fetched
    # (and cached until the next resume).
    #
    # Returns the response body: { "result" => String, "type" => String,
    # "variablesReference" => Integer }.
    def evaluate(expression, frame_id: nil, context: "repl", timeout: DEFAULT_TIMEOUT)
      ensure_connected!
      ensure_not_degraded!
      @mutex.synchronize do
        fid = frame_id || current_frame_id_locked(timeout: timeout)
        send_request("evaluate", {
          expression: expression,
          frameId: fid,
          context: context,
        }, timeout: timeout, abort_when_degraded: true)
      end
    end

    # Run a console debugger command through the DAP evaluate `,COMMAND`
    # passthrough. The command's output arrives asynchronously as output
    # events, so this drains events until the stream goes idle and returns
    # the collected text.
    #
    # Note: resuming commands (c, n, s, ...) must NOT go through here —
    # use the dedicated control methods so client state stays consistent.
    def run_debug_command(command, timeout: DEFAULT_TIMEOUT, output_idle: 0.3)
      ensure_connected!
      @mutex.synchronize do
        output_start = @output_buffer.size
        send_request("evaluate", {
          expression: ",#{command}",
          context: "repl",
        }, timeout: timeout)
        drain_events_locked(idle: output_idle, deadline: Time.now + timeout)
        @output_buffer.slice!(output_start..).to_a.join
      end
    end

    # Replace the breakpoints for one source file (DAP setBreakpoints
    # semantics: the given list is the complete new set for that file).
    # breakpoints: array of { line:, condition:, hit_condition:, log_message: }.
    # Returns the verified breakpoint list from the server.
    def set_line_breakpoints(path, breakpoints, timeout: DEFAULT_TIMEOUT)
      args = {
        source: { path: path },
        breakpoints: breakpoints.map { |bp|
          entry = { line: bp.fetch(:line) }
          entry[:condition] = bp[:condition] if bp[:condition]
          entry[:hitCondition] = bp[:hit_condition] if bp[:hit_condition]
          entry[:logMessage] = bp[:log_message] if bp[:log_message]
          entry
        },
      }
      body = request("setBreakpoints", args, timeout: timeout)
      body["breakpoints"] || []
    end

    # Replace the exception (catch) breakpoints. Arbitrary exception class
    # names are registered via the DAP-standard exceptionOptions argument
    # (debug gem >= the exceptionOptions patch; capability:
    # supportsExceptionOptions). Matching follows the console `catch`
    # command: subclasses of the named classes are caught too.
    #
    # class_names: exception class names, e.g. ["ActiveRecord::RecordNotFound"].
    # filters: optional built-in filter ids ("any", "RuntimeError").
    # Passing empty arguments clears all exception breakpoints.
    def set_exception_breakpoints(class_names, filters: [], break_mode: "always", timeout: DEFAULT_TIMEOUT)
      args = {
        filters: filters,
        exceptionOptions: class_names.map { |name|
          { path: [{ names: [name] }], breakMode: break_mode }
        },
      }
      body = request("setExceptionBreakpoints", args, timeout: timeout)
      body["breakpoints"] || []
    end

    # Control requests. Each returns as soon as the server acknowledges the
    # request; the actual stop is observed via wait_for_stopped.
    def continue_execution(timeout: DEFAULT_TIMEOUT)
      resume_request("continue", timeout: timeout)
    end

    def step_over(timeout: DEFAULT_TIMEOUT)
      resume_request("next", timeout: timeout)
    end

    def step_in(timeout: DEFAULT_TIMEOUT)
      resume_request("stepIn", timeout: timeout)
    end

    def step_out(timeout: DEFAULT_TIMEOUT)
      resume_request("stepOut", timeout: timeout)
    end

    # Ask the debug gem to pause the debuggee. The server signals itself
    # (SIGURG), so this works identically for local and remote (TCP/Docker)
    # connections — unlike the console protocol, where the client had to
    # deliver the signal. The stop is observed via wait_for_stopped.
    def pause(timeout: DEFAULT_TIMEOUT)
      ensure_connected!
      @mutex.synchronize do
        send_request("pause", nil, timeout: timeout)
      end
      true
    end

    # Wait until the debuggee stops (breakpoint, exception, step, pause) or
    # the session ends. An optional interrupt_check block is polled every
    # 0.5s; returning true aborts the wait.
    #
    # Returns { type: :stopped, body: <event body> } on stop,
    #         { type: :terminated, exit_code: Integer|nil } when the session ended,
    #         { type: :interrupted } / { type: :timeout } otherwise.
    def wait_for_stopped(timeout: CONTINUE_TIMEOUT, &interrupt_check)
      @mutex.synchronize do
        if !@terminated && @stopped_events.empty? && (@socket.nil? || @socket.closed?)
          raise SessionError, "Not connected to a DAP session. Use 'connect' to establish a connection."
        end

        wait_for_stopped_locked(timeout: timeout, &interrupt_check)
      end
    end

    def threads(timeout: DEFAULT_TIMEOUT)
      body = request("threads", nil, timeout: timeout)
      body["threads"] || []
    end

    def stack_trace(thread_id: nil, start_frame: 0, levels: 100, timeout: DEFAULT_TIMEOUT)
      ensure_connected!
      ensure_not_degraded!
      @mutex.synchronize do
        stack_trace_locked(thread_id: thread_id, start_frame: start_frame,
                           levels: levels, timeout: timeout)
      end
    end

    def scopes(frame_id, timeout: DEFAULT_TIMEOUT)
      ensure_not_degraded!
      body = request("scopes", { frameId: frame_id }, timeout: timeout, abort_when_degraded: true)
      body["scopes"] || []
    end

    def variables(variables_reference, timeout: DEFAULT_TIMEOUT)
      ensure_not_degraded!
      body = request("variables", { variablesReference: variables_reference }, timeout: timeout, abort_when_degraded: true)
      body["variables"] || []
    end

    # Return all buffered output event text (debugger console messages) and
    # clear the buffer.
    def take_output
      @mutex.synchronize do
        out = @output_buffer.join
        @output_buffer.clear
        out
      end
    end

    private

    def ensure_connected!
      return if connected?

      raise SessionError, "Not connected to a DAP session. Use 'connect' to establish a connection."
    end

    # Frame-dependent requests (stackTrace/scopes/variables/evaluate) never
    # get a response once the session is degraded by a simultaneous
    # multi-thread stop — fail fast with guidance instead of timing out.
    def ensure_not_degraded!
      return unless degraded?

      raise SessionError, degraded_error_message
    end

    def abort_connection
      if @socket && !@socket.closed?
        @socket.close rescue nil
      end
      @socket = nil
      @rbuf = +"".b
      @connected = false
      @stopped = false
      @thread_id = nil
      @current_frame_id = nil
      @multi_stop_thread_ids = nil
      @stopped_events.clear
    end

    def resume_request(command, timeout:)
      ensure_connected!
      @mutex.synchronize do
        args = @thread_id ? { threadId: @thread_id } : nil
        send_request(command, args, timeout: timeout)
        @stopped = false
        @current_frame_id = nil
      end
      true
    end

    # Send one request and read messages until its response arrives.
    # Events read in the meantime are dispatched to handle_message.
    # abort_when_degraded: give up as soon as a mid-wait stopped event flips
    # the session into the degraded state (the pending frame request will
    # never be answered) instead of running out the full timeout.
    # Must be called while holding @mutex.
    def send_request(command, arguments = nil, timeout: DEFAULT_TIMEOUT, abort_when_degraded: false)
      seq = (@seq += 1)
      msg = { seq: seq, type: "request", command: command }
      msg[:arguments] = arguments unless arguments.nil?
      write_message(msg)

      deadline = Time.now + timeout
      loop do
        raise SessionError, degraded_error_message if abort_when_degraded && degraded?

        m = read_message(deadline)
        if m["type"] == "response" && m["request_seq"] == seq
          unless m["success"]
            detail = [m["message"], m.dig("body", "result")].compact.reject(&:empty?).join(": ")
            detail = "(no message)" if detail.empty?
            raise SessionError, "DAP request '#{command}' failed: #{detail}"
          end
          return m["body"] || {}
        end
        handle_message(m)
      end
    rescue DebugMcp::TimeoutError
      raise DebugMcp::TimeoutError,
        "Timeout after #{timeout}s waiting for DAP response to '#{command}'. " \
        "The debuggee may be busy or the session may be stuck."
    end

    # Must be called while holding @mutex.
    def wait_for_stopped_locked(timeout:, &interrupt_check)
      return { type: :stopped, body: @stopped_events.shift } if @stopped_events.any?
      return { type: :terminated, exit_code: @exit_code } if @terminated

      deadline = Time.now + timeout
      loop do
        return { type: :interrupted } if interrupt_check&.call

        remaining = deadline - Time.now
        return { type: :timeout } if remaining <= 0

        slice = [remaining, INTERRUPT_POLL_INTERVAL].min
        begin
          handle_message(read_message(Time.now + slice))
        rescue DebugMcp::TimeoutError
          next # poll slice expired; re-check interrupt and deadline
        rescue ConnectionError
          @terminated = true
        end

        return { type: :stopped, body: @stopped_events.shift } if @stopped_events.any?
        return { type: :terminated, exit_code: @exit_code } if @terminated
      end
    end

    # Read messages until no data arrives for `idle` seconds (or deadline).
    # Used to collect asynchronous output events after `,COMMAND` evaluate.
    # Must be called while holding @mutex.
    def drain_events_locked(idle:, deadline:)
      loop do
        slice_deadline = [Time.now + idle, deadline].min
        handle_message(read_message(slice_deadline))
      end
    rescue DebugMcp::TimeoutError, ConnectionError
      # Idle (or connection gone) — done draining.
    end

    # Must be called while holding @mutex.
    def stack_trace_locked(thread_id: nil, start_frame: 0, levels: 100, timeout: DEFAULT_TIMEOUT)
      tid = thread_id || current_thread_id_locked(timeout: timeout)
      body = send_request("stackTrace", {
        threadId: tid,
        startFrame: start_frame,
        levels: levels,
      }, timeout: timeout, abort_when_degraded: true)
      body["stackFrames"] || []
    end

    # Must be called while holding @mutex.
    def current_thread_id_locked(timeout:)
      return @thread_id if @thread_id

      body = send_request("threads", nil, timeout: timeout)
      tid = body["threads"]&.first&.[]("id")
      raise SessionError, "No debuggee thread available. Is the process stopped?" unless tid

      @thread_id = tid
    end

    # Must be called while holding @mutex.
    def current_frame_id_locked(timeout:)
      return @current_frame_id if @current_frame_id

      frames = stack_trace_locked(levels: 1, timeout: timeout)
      frame_id = frames.first&.[]("id")
      unless frame_id
        raise SessionError, "No stack frame available. The debuggee must be stopped to evaluate code."
      end

      @current_frame_id = frame_id
    end

    def handle_message(msg)
      return msg unless msg["type"] == "event"

      body = msg["body"] || {}
      case msg["event"]
      when "stopped"
        # A stopped event arriving while already stopped can only be a
        # duplicate announcement of the current stop: the debug gem stops
        # all threads on suspend, so no new stop can occur until a resume.
        # Duplicates happen when an attach races the debuggee's suspend
        # (both the live suspend event and the configurationDone synthetic
        # stopped event are sent). @stopped is flipped to false only after
        # a resume request is acknowledged, so genuine stops are kept.
        if @stopped
          # A stopped event for a DIFFERENT thread while already stopped
          # means several threads hit breakpoints in the same suspend
          # window — the state the debug gem's DAP session cannot serve
          # (see #degraded?). Same-thread duplicates are attach races.
          tid = body["threadId"]
          if tid && @thread_id && tid != @thread_id
            @multi_stop_thread_ids ||= [@thread_id]
            @multi_stop_thread_ids << tid unless @multi_stop_thread_ids.include?(tid)
          end
        else
          @stopped = true
          @thread_id = body["threadId"] || @thread_id
          @current_frame_id = nil
          @stopped_events << body
        end
      when "output"
        @output_buffer << body["output"].to_s
      when "continued"
        @stopped = false
        @current_frame_id = nil
      when "exited"
        @exit_code = body["exitCode"]
        @terminated = true
      when "terminated"
        @terminated = true
      end
      msg
    end

    def write_message(hash)
      json = JSON.generate(hash)
      @socket.write("Content-Length: #{json.bytesize}\r\n\r\n#{json}".b)
      @socket.flush
    rescue Errno::EPIPE, Errno::ECONNRESET, IOError => e
      @connected = false
      raise ConnectionError, "Connection lost while sending DAP request: #{e.message}"
    end

    # Read one Content-Length framed JSON message, filling the internal
    # buffer from the socket as needed. Raises DebugMcp::TimeoutError when
    # the deadline passes and ConnectionError on EOF.
    def read_message(deadline)
      header_end = nil
      until (header_end = @rbuf.index("\r\n\r\n"))
        fill_rbuf(deadline)
      end

      header = @rbuf[0...header_end]
      unless header =~ /Content-Length:\s*(\d+)/
        raise ConnectionError, "Malformed DAP header: #{header.inspect}"
      end

      length = ::Regexp.last_match(1).to_i
      body_start = header_end + 4
      until @rbuf.bytesize >= body_start + length
        fill_rbuf(deadline)
      end

      body = @rbuf.byteslice(body_start, length)
      @rbuf = @rbuf.byteslice(body_start + length, @rbuf.bytesize) || +"".b
      JSON.parse(body.force_encoding(Encoding::UTF_8).scrub)
    end

    def fill_rbuf(deadline)
      remaining = deadline - Time.now
      raise DebugMcp::TimeoutError, "Timeout waiting for DAP message" if remaining <= 0

      unless @socket.wait_readable(remaining)
        raise DebugMcp::TimeoutError, "Timeout waiting for DAP message"
      end

      data = @socket.read_nonblock(READ_CHUNK, exception: false)
      case data
      when :wait_readable
        nil
      when nil
        @connected = false
        raise ConnectionError, "DAP connection closed by the debuggee. The target process may have exited."
      else
        @rbuf << data
      end
    rescue Errno::ECONNRESET, IOError => e
      @connected = false
      raise ConnectionError, "DAP connection lost: #{e.message}"
    end
  end
end
