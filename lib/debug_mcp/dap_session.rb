# frozen_string_literal: true

require_relative "dap_client"
require_relative "source_tagging"

module DebugMcp
  # Tool-facing semantics on top of DapClient.
  #
  # DapClient speaks the protocol; DapSession owns everything the MCP tools
  # need beyond raw requests: a breakpoint registry with stable numbering
  # (DAP's setBreakpoints replaces the whole per-file set, so something has
  # to remember it), code evaluation with stdout capture and error
  # detection, and text rendering of stops/contexts for the agent.
  #
  # SessionManager stores a DapSession in the same slot a DebugClient
  # occupies for console sessions, so this class also exposes the small
  # surface SessionManager and ExitMessageBuilder rely on (pid, paused,
  # connected?, wait_thread, stdout_file, ...).
  class DapSession
    EVAL_TIMEOUT = 15
    CONTINUE_TIMEOUT = 30
    # How long to wait for a `,break Class#method` to show up in the
    # debugger's breakpoint list (command processing is asynchronous and can
    # take seconds when the class is not defined yet).
    METHOD_BP_VERIFY_TIMEOUT = 6

    # Pattern for detecting framework/gem frames in call stacks (kept in
    # sync with Tools::GetContext::FRAMEWORK_PATH_PATTERN).
    FRAMEWORK_PATH_PATTERN = %r{/gems/|/\.rbenv/|/\.bundle/|/vendor/bundle/|\[C\]|/ruby/\d}

    Breakpoint = Struct.new(:number, :type, :file, :line, :spec, :condition, :one_shot, :verified,
                            keyword_init: true)

    attr_reader :client, :port
    attr_accessor :stdout_file, :stderr_file, :wait_thread, :script_file, :script_args,
      :listen_ports, :pending_http

    # Connect to a debug gem socket in DAP mode and detect the target PID.
    # localfs: whether the debuggee shares this machine's file system (nil =
    # DapClient's default: true for UNIX sockets, false for TCP). Local
    # processes reached via TCP (e.g. run_script) must pass true, or the
    # debug gem cannot map source paths for breakpoints.
    def self.connect(path: nil, host: nil, port: nil, pause: true, connect_timeout: nil,
                     localfs: nil, initial_stop_wait: DapClient::INITIAL_STOP_WAIT)
      # Default to a local debuggee (breakpoint paths resolve on this file
      # system) — Docker/remote callers must pass localfs: false explicitly
      # (via connect's remote: true), same as the console protocol's
      # unix-socket Docker convention.
      localfs = true if localfs.nil?

      client = DapClient.new
      result = client.connect(path: path, host: host, port: port, pause: pause,
                              localfs: localfs,
                              timeout: connect_timeout || DapClient::DEFAULT_TIMEOUT,
                              initial_stop_wait: initial_stop_wait)
      new(client, initial_stop: result[:stopped], port: port, socket_path: path,
          remote: !localfs)
    end

    def initialize(client, initial_stop: nil, port: nil, socket_path: nil, remote: false)
      @client = client
      @initial_stop = initial_stop
      @remote = remote
      @port = port&.to_i
      @breakpoints = {}
      @next_bp_number = 1
      @listen_ports = []
      detect_pid(socket_path)
      # Discard the handshake output (the debug gem's REPL welcome banner)
      # so it doesn't pollute later stop/exit reports.
      @client.take_output
    end

    def dap?
      true
    end

    # True when the debuggee does not share this machine's file system /
    # PID namespace (Docker etc.). read_file/list_files then go through
    # in-process evaluation, and the host never signals the target PID.
    def remote
      @remote
    end

    # --- SessionManager / ExitMessageBuilder compatibility -----------------

    def pid
      @pid
    end

    def connected?
      @client.connected?
    end

    def paused
      @client.stopped?
    end

    def process_finished?(timeout: 1)
      return true if @client.terminated?
      return false unless wait_thread

      wait_thread.join(timeout)
      !wait_thread.alive?
    end

    def read_stdout_output
      read_captured_file(@stdout_file)
    end

    def read_stderr_output
      read_captured_file(@stderr_file)
    end

    # Full disconnect: the debug gem's DAP disconnect handler clears all
    # breakpoints and resumes the debuggee, so no manual cleanup pass is
    # needed (unlike the console protocol's ClientCleanup).
    def disconnect
      @client.disconnect
      cleanup_captured_files
      true
    end

    # Shutdown path for signal trap context, where Mutex#synchronize (used
    # by every normal DapClient request) raises ThreadError. Writes the
    # disconnect request fire-and-forget and closes the socket.
    def emergency_disconnect
      @client.write_request_raw("disconnect", { terminateDebuggee: false })
      true
    end

    def close_socket
      @client.hard_close
      cleanup_captured_files
    end

    # --- Evaluation ---------------------------------------------------------

    # Evaluate Ruby code in the current (top) frame with stdout capture and
    # structured error detection.
    #
    # Returns { value: String, stdout: String|nil, error: String|nil }.
    # `value` is the inspect representation of the result; `error` is
    # "ExceptionClass: message" when the code raised.
    #
    # Unlike the console path, no Base64 dance is needed: DAP requests are
    # JSON, so multi-line and non-ASCII code pass through unmodified.
    def eval_code(code, timeout: EVAL_TIMEOUT)
      ensure_stopped!

      # Proactive recovery: a previous timeout may have left $stdout
      # redirected to the capture StringIO.
      begin
        @client.evaluate('$stdout = STDOUT if $stdout != STDOUT; nil', timeout: 3)
      rescue DebugMcp::Error
        # Best-effort
      end

      # Keep catch breakpoints from firing on exceptions raised (and
      # rescued) inside the evaluated code. With DAP the suspension is a
      # single replace request — no info-breakpoints text parsing.
      catch_names = @breakpoints.values.select { |bp| bp.type == :catch }.map(&:spec)
      @client.set_exception_breakpoints([]) if catch_names.any?

      stdout_redirected = false
      begin
        # Unlike console sessions, DAP debuggees don't have StringIO loaded
        # as a side effect of the debug gem's UI; require it when missing.
        # In signal trap context that require can raise ThreadError or hang
        # (load lock), so it is guarded and the whole redirect is
        # best-effort: on failure the eval simply runs without stdout capture.
        begin
          result = @client.evaluate(
            "unless defined?(StringIO); begin; require 'stringio'; rescue Exception; nil; end; end; " \
            "if defined?(StringIO); $__debug_mcp_cap = StringIO.new; $stdout = $__debug_mcp_cap; :redirected; end",
            timeout: 3,
          )["result"]
          stdout_redirected = result == ":redirected"
        rescue DebugMcp::Error
          stdout_redirected = false
        end

        # The evaluate response is only a truncated display preview, so the
        # result value is staged in a global and its exact inspect / the
        # captured stdout / the error are fetched via eval_string.
        wrapped = "$__debug_mcp_err = nil; $__debug_mcp_val = begin; #{SourceTagging.wrap(code)}; " \
                  'rescue => __e; $__debug_mcp_err = "#{__e.class}: #{__e.message}"; nil; end; nil'
        @client.evaluate(wrapped, timeout: timeout)

        value = eval_string("$__debug_mcp_val.inspect", max_bytes: EVAL_VALUE_MAX_BYTES) || "nil"

        captured = nil
        if stdout_redirected
          captured = eval_string(
            "($stdout = STDOUT; $__debug_mcp_cap) ? $__debug_mcp_cap.string : nil",
            max_bytes: EVAL_STDOUT_MAX_BYTES,
          )
          stdout_redirected = false
        end

        error = eval_string("$__debug_mcp_err.tap { $__debug_mcp_val = nil }")

        { value: value, stdout: captured, error: error }
      ensure
        if stdout_redirected
          @client.evaluate('$stdout = STDOUT; nil', timeout: 3) rescue nil
        end
        if catch_names.any?
          @client.set_exception_breakpoints(catch_names) rescue nil
        end
      end
    end

    # Caps for eval_code fetches: keep even pathological values (huge AR
    # relations, noisy stdout) bounded while staying far above typical use.
    EVAL_VALUE_MAX_BYTES = 20_000
    EVAL_STDOUT_MAX_BYTES = 20_000

    # Evaluate a raw expression and return its inspect representation.
    # NOTE: DAP evaluate results are display previews — the debug gem
    # truncates them via LimitedPP at ~180 chars and splits long strings
    # into `"a" + "b"` chunks. Use eval_string when the exact value matters.
    def eval_expression(expression, timeout: EVAL_TIMEOUT)
      ensure_stopped!
      @client.evaluate(expression, timeout: timeout)["result"]
    end

    # Byte size of one staged-string slice per fetch round-trip. Must stay
    # (with quotes) under the debug gem's 180-char display cap.
    STRING_FETCH_CHUNK = 120
    # Default cap for eval_string fetches (decoded bytes) — a safety net
    # against pathological values, generous enough for logs/JSON payloads.
    STRING_FETCH_MAX_BYTES = 200_000

    # Evaluate an expression and return its exact String value (#to_s), or
    # nil when the expression yields nil / raises / produces an empty string.
    #
    # DAP evaluate responses are LimitedPP display previews (truncated at
    # ~180 chars, pp-chunked), so the value is staged base64-encoded in a
    # global on the debuggee and fetched in slices that fit under the cap.
    def eval_string(expression, timeout: EVAL_TIMEOUT, max_bytes: STRING_FETCH_MAX_BYTES)
      ensure_stopped!

      size_result = @client.evaluate(
        "$__debug_mcp_str = [(#{expression})].map { |__dm_v| " \
        "__dm_v.nil? ? nil : [__dm_v.to_s].pack('m0') }.first; " \
        "$__debug_mcp_str ? $__debug_mcp_str.bytesize : nil",
        timeout: timeout,
      )["result"]
      return nil unless size_result&.match?(/\A\d+\z/)

      total = size_result.to_i
      return nil if total.zero?

      # Base64 length for max_bytes of decoded payload, 4-byte aligned.
      b64_limit = ((max_bytes + 2) / 3) * 4
      fetch_total = [total, b64_limit].min

      b64 = +""
      pos = 0
      while pos < fetch_total
        chunk = @client.evaluate("$__debug_mcp_str[#{pos}, #{STRING_FETCH_CHUNK}]", timeout: timeout)["result"]
        unless chunk&.start_with?('"')
          raise SessionError, "Unexpected slice result while fetching a string value: #{chunk.inspect}"
        end

        b64 << chunk.delete('"')
        pos += STRING_FETCH_CHUNK
      end

      begin
        @client.evaluate("$__debug_mcp_str = nil", timeout: 3)
      rescue DebugMcp::Error
        # Best-effort cleanup of the staging global
      end

      value = b64.unpack1("m").force_encoding(Encoding::UTF_8)
      value = value.scrub unless value.valid_encoding?
      value << "\n... (truncated at #{max_bytes} bytes)" if total > fetch_total
      value.empty? ? nil : value
    end

    # Check breakpoint condition syntax in the target process.
    # Returns a warning string when the condition does not compile, nil otherwise.
    def validate_condition_syntax(condition)
      message = eval_string(
        "begin; RubyVM::InstructionSequence.compile(#{condition.inspect}); nil; " \
        "rescue SyntaxError => __e; __e.message; end",
        timeout: 5,
      )
      return nil unless message

      "WARNING: Condition may have a syntax error: #{message}\n" \
      "The breakpoint was set but will never fire if the condition is invalid."
    rescue DebugMcp::Error
      nil
    end

    # --- Breakpoints --------------------------------------------------------

    # Set a line breakpoint. Returns { text: } describing the outcome.
    def set_line_breakpoint(file, line, condition: nil, one_shot: nil)
      path = File.expand_path(file)
      if (dup = @breakpoints.values.find { |b| b.type == :line && b.file == path && b.line == line && b.condition == condition })
        return { text: "Already set: breakpoint ##{dup.number} exists at this location. No new breakpoint created." }
      end

      bp = Breakpoint.new(number: next_number, type: :line, file: path, line: line,
                          condition: condition, one_shot: one_shot ? true : false)
      @breakpoints[bp.number] = bp
      results = sync_line_breakpoints(path)

      # The response lists the file's breakpoints in the order sent; ours is last.
      verified = results.last
      bp.verified = verified && verified["verified"] != false
      unless bp.verified
        @breakpoints.delete(bp.number)
        sync_line_breakpoints(path)
        return { text: "Error: Breakpoint could not be verified at #{file}:#{line}. " \
                       "#{verified && verified['message']}".strip }
      end

      text = "##{bp.number}  BP - Line  #{path}:#{line}"
      text += " (condition: #{condition})" if condition
      text += "\n(one-shot: will be auto-removed after first hit)" if bp.one_shot
      { text: text }
    end

    # Set a method breakpoint (e.g. "User#save"). DAP's setFunctionBreakpoints
    # is a no-op in the debug gem, so this goes through the `,COMMAND`
    # console passthrough. The passthrough is asynchronous — the debuggee
    # queues the command and emits its output as later output events — so the
    # drained text can be empty or partial. The debugger's breakpoint list is
    # the authority on whether the breakpoint exists: poll it until the entry
    # appears or the deadline passes. When the class is not defined yet the
    # debug gem registers the breakpoint as "(pending)" and activates it once
    # the class/method is defined; that counts as success here.
    def set_method_breakpoint(spec, condition: nil)
      if (dup = @breakpoints.values.find { |b| b.type == :method && b.spec == spec && b.condition == condition })
        return { text: "Already set: breakpoint ##{dup.number} exists for #{spec}. No new breakpoint created." }
      end

      command = "break #{spec}"
      command += " if: #{condition}" if condition
      collected = @client.run_debug_command(command)

      status_line = nil
      deadline = Time.now + METHOD_BP_VERIFY_TIMEOUT
      loop do
        listing = @client.run_debug_command("info breakpoints")
        collected += listing
        status_line = listing.lines.find { |l| method_bp_line?(l, spec) }
        break if status_line || Time.now >= deadline

        sleep 0.2
      end

      if collected.include?("duplicated breakpoint")
        return { text: "Already set: the debugger reports an existing breakpoint for #{spec}. No new breakpoint created." }
      end
      unless status_line
        return { text: "Error: Could not set method breakpoint '#{spec}'. Debugger output:\n#{collected}".strip, error: true }
      end

      pending = status_line.include?("(pending)")
      bp = Breakpoint.new(number: next_number, type: :method, spec: spec,
                          condition: condition, one_shot: false, verified: !pending)
      @breakpoints[bp.number] = bp
      text = "##{bp.number}  BP - Method  #{spec}#{condition ? " (condition: #{condition})" : ""}"
      text += if pending
        " [pending: the class/method is not defined yet — activates once it is]"
      else
        "\n(debugger: #{status_line.strip})"
      end
      { text: text }
    end

    # Set an exception (catch) breakpoint via the DAP-standard
    # exceptionOptions. Subclasses are caught too (ancestor matching, same
    # as the console `catch` command).
    def set_catch_breakpoint(exception_class)
      if (dup = @breakpoints.values.find { |b| b.type == :catch && b.spec == exception_class })
        return { text: "Already set: breakpoint ##{dup.number} catches #{exception_class}." }
      end

      bp = Breakpoint.new(number: next_number, type: :catch, spec: exception_class, one_shot: false)
      @breakpoints[bp.number] = bp
      results = sync_catch_breakpoints

      verified = results.last
      bp.verified = verified && verified["verified"] != false
      unless bp.verified
        @breakpoints.delete(bp.number)
        sync_catch_breakpoints
        return { text: "Error: Exception breakpoint for #{exception_class} was not accepted. " \
                       "#{verified && verified['message']}".strip }
      end

      { text: "##{bp.number}  BP - Catch  \"#{exception_class}\" (subclasses included)" }
    end

    # Remove a breakpoint by our registry number. Returns { text: }.
    def remove_breakpoint(number)
      bp = @breakpoints.delete(number)
      return { text: "Error: Breakpoint ##{number} not found.\n#{breakpoints_text}", error: true } unless bp

      case bp.type
      when :line
        sync_line_breakpoints(bp.file)
      when :catch
        sync_catch_breakpoints
      when :method
        delete_method_breakpoint(bp)
      end
      { text: "Deleted breakpoint ##{number} (#{describe_breakpoint(bp)})" }
    end

    # Remove breakpoints matching named criteria (file+line, method spec,
    # or exception class). Returns { text:, error: }.
    def remove_breakpoints_by(file: nil, line: nil, method: nil, exception_class: nil)
      matches = @breakpoints.values.select do |bp|
        if exception_class
          bp.type == :catch && bp.spec == exception_class
        elsif method
          bp.type == :method && bp.spec == method
        elsif file && line
          bp.type == :line && bp.line == line &&
            (bp.file == File.expand_path(file) || bp.file.end_with?(file))
        end
      end

      if matches.empty?
        return { text: "No matching breakpoint found.\n\nCurrent breakpoints:\n#{breakpoints_text}", error: true }
      end

      texts = matches.map { |bp| remove_breakpoint(bp.number)[:text] }
      { text: texts.join("\n") }
    end

    def remove_all_breakpoints
      bps = @breakpoints.values
      @breakpoints.clear
      bps.select { |b| b.type == :line }.map(&:file).uniq.each { |f| sync_line_breakpoints(f) }
      sync_catch_breakpoints if bps.any? { |b| b.type == :catch }
      bps.select { |b| b.type == :method }.each { |b| delete_method_breakpoint(b) }
      { text: "Deleted all #{bps.size} breakpoint(s)." }
    end

    def breakpoints_text
      return "No breakpoints." if @breakpoints.empty?

      @breakpoints.values.map { |bp| "##{bp.number}  #{describe_breakpoint(bp)}" }.join("\n")
    end

    def breakpoint_count
      @breakpoints.size
    end

    # --- Execution control --------------------------------------------------

    def continue_execution(timeout: CONTINUE_TIMEOUT, &interrupt_check)
      run_and_wait(:continue_execution, timeout: timeout, &interrupt_check)
    end

    def step_over(timeout: CONTINUE_TIMEOUT)
      run_and_wait(:step_over, timeout: timeout)
    end

    def step_in(timeout: CONTINUE_TIMEOUT)
      run_and_wait(:step_in, timeout: timeout)
    end

    def step_out(timeout: CONTINUE_TIMEOUT)
      run_and_wait(:step_out, timeout: timeout)
    end

    # Wait for the running debuggee to stop WITHOUT resuming it first (the
    # DAP analog of DebugClient#wait_for_breakpoint). Used when something
    # external (e.g. an HTTP request) is expected to trigger a breakpoint.
    def wait_for_stop(timeout: CONTINUE_TIMEOUT, &interrupt_check)
      @client.wait_for_stopped(timeout: timeout, &interrupt_check)
    end

    # DebugClient-compatible name, used by tools whose code paths serve
    # both protocols (e.g. the rails_* tools).
    def auto_repause!
      ensure_stopped!
    end

    # True when the stopped thread is in signal trap context (the state a
    # SIGURG attach-pause leaves a process in). Thread operations — Mutex
    # locks, and notably Zeitwerk's const_added hook, i.e. DEFINING A NEW
    # TOP-LEVEL CONSTANT in a Rails app — raise ThreadError there.
    # DebugClient-compatible name (RailsHelper.trap_context? probes for it).
    def in_trap_context?
      eval_expression(
        "begin; Mutex.new.lock.unlock; false; rescue ThreadError; true; end",
        timeout: 5,
      ) == "true"
    rescue DebugMcp::Error
      false
    end

    # Bring the session to a stopped state. Waits briefly for an in-flight
    # stop, then asks the debug gem to pause (server-side SIGURG — works
    # for local and remote alike). Raises SessionError when the process
    # cannot be stopped.
    def ensure_stopped!
      return false if @client.stopped?

      result = @client.wait_for_stopped(timeout: 0.5)
      return true if result[:type] == :stopped
      raise_terminated!(result) if result[:type] == :terminated

      @client.pause
      result = @client.wait_for_stopped(timeout: 5)
      case result[:type]
      when :stopped then true
      when :terminated then raise_terminated!(result)
      else
        raise SessionError, "Process is not paused and could not be paused via DAP. " \
                            "The process may be blocked in C-level IO. Use 'disconnect' and reconnect."
      end
    end

    # --- Rendering ----------------------------------------------------------

    def initial_stop_report
      return "Connected via DAP. The process is running (not paused)." unless @client.stopped?

      body = @initial_stop || {}
      stop_report(body, header: "Connected via DAP — process paused.")
    end

    # Render a stop into agent-facing text: reason, location, source snippet.
    def stop_report(stopped_body, header: nil)
      reason = stopped_body["reason"]
      description = stopped_body["description"] || stopped_body["text"]

      frames = safe_stack_trace(levels: 1)
      frame = frames.first
      lines = []
      lines << header if header
      lines << "Stop by: #{reason}#{description ? " — #{description}" : ""}" if reason

      if frame
        path = frame.dig("source", "path")
        line = frame["line"]
        lines << "=> #{frame['name']} at #{path}:#{line}"
        snippet = source_snippet(path, line)
        lines << "\n#{snippet}" if snippet
      end

      lines << "\nWARNING: #{@client.degraded_error_message}" if @client.degraded?

      lines.compact.join("\n")
    end

    # Handle the outcome of a resume+wait. Returns
    # { type: :stopped | :terminated | :timeout | :interrupted, text: String }.
    def handle_stop_outcome(result, exit_header: "Program finished execution.")
      case result[:type]
      when :stopped
        note = consume_one_shot(result[:body])
        text = stop_report(result[:body])
        text += "\n\n#{note}" if note
        { type: :stopped, text: text }
      when :terminated
        { type: :terminated, text: build_exit_text(exit_header) }
      when :interrupted
        { type: :interrupted, text: "Wait interrupted." }
      else
        { type: :timeout, text: nil }
      end
    end

    # Full context: location, locals, ivars, call stack, breakpoints.
    def context_text
      ensure_stopped!
      parts = []

      if @client.degraded?
        return "WARNING: #{@client.degraded_error_message}\n\n" \
               "=== Breakpoints ===\n#{breakpoints_text}"
      end

      frames = safe_stack_trace(levels: 100)
      frame = frames.first

      if frame
        path = frame.dig("source", "path")
        line = frame["line"]
        location = "#{frame['name']} at #{path}:#{line}"
        snippet = source_snippet(path, line)
        parts << "=== Current Location ===\n#{location}#{snippet ? "\n\n#{snippet}" : ""}"
      end

      locals, self_ref = local_variables_with_self_ref(frame)
      parts << "=== Local Variables ===\n#{render_variables(locals)}"
      parts << "=== Instance Variables ===\n#{render_instance_variables(self_ref)}"
      parts << "=== Call Stack ===\n#{render_call_stack(frames)}"
      parts << "=== Breakpoints ===\n#{breakpoints_text}"
      parts.join("\n\n")
    end

    def run_debug_command(command, timeout: EVAL_TIMEOUT)
      ensure_stopped!
      @client.run_debug_command(command, timeout: timeout)
    end

    def build_exit_text(header)
      ExitMessageBuilder.build_exit_message(header, final_program_output, self)
    end

    private

    def next_number
      n = @next_bp_number
      @next_bp_number += 1
      n
    end

    def describe_breakpoint(bp)
      case bp.type
      when :line
        desc = "BP - Line  #{bp.file}:#{bp.line}"
        desc += " (condition: #{bp.condition})" if bp.condition
        desc += " [one-shot]" if bp.one_shot
        desc
      when :method
        desc = "BP - Method  #{bp.spec}"
        desc += " (condition: #{bp.condition})" if bp.condition
        desc += " [pending: activates when the class/method is defined]" unless bp.verified
        desc
      when :catch
        "BP - Catch  \"#{bp.spec}\" (subclasses included)"
      end
    end

    # Re-send the complete line breakpoint set for one file (DAP replace
    # semantics). Returns the server's verified breakpoint list.
    def sync_line_breakpoints(file)
      entries = @breakpoints.values.select { |b| b.type == :line && b.file == file }
      @client.set_line_breakpoints(
        file,
        entries.map { |b| { line: b.line, condition: b.condition }.compact },
      )
    end

    def sync_catch_breakpoints
      names = @breakpoints.values.select { |b| b.type == :catch }.map(&:spec)
      @client.set_exception_breakpoints(names)
    end

    # Method breakpoints live in the debug gem's own numbering (registered
    # via the `,break` passthrough) and those numbers shift as breakpoints
    # come and go, so the current number is looked up at deletion time.
    def delete_method_breakpoint(bp)
      output = @client.run_debug_command("info breakpoints")
      output.each_line do |line|
        next unless method_bp_line?(line, bp.spec)
        next unless (m = line.match(/#(\d+)/))

        # A deferred breakpoint may have activated since it was set.
        bp.verified = true unless line.include?("(pending)")
        @client.run_debug_command("delete #{m[1]}")
        return true
      end
      false
    rescue DebugMcp::Error
      false
    end

    # Does this `info breakpoints` line describe the method breakpoint for
    # spec? Requires the spec to be delimited so "Foo#bar" does not match a
    # line for "Foo#bar_baz". Matches both active and "(pending)" entries.
    def method_bp_line?(line, spec)
      line.match?(/BP - Method(?: \(pending\))?\s+#{Regexp.escape(spec)}(?:\s|$)/)
    end

    def run_and_wait(control, timeout:, &interrupt_check)
      ensure_stopped!
      @client.public_send(control)
      result = @client.wait_for_stopped(timeout: timeout, &interrupt_check)
      result
    end

    # Auto-remove a one-shot line breakpoint when the stop location matches.
    # Returns a note string, or nil.
    def consume_one_shot(stopped_body)
      return nil unless stopped_body["reason"] == "breakpoint"

      one_shots = @breakpoints.values.select { |b| b.type == :line && b.one_shot }
      return nil if one_shots.empty?

      frame = safe_stack_trace(levels: 1).first
      return nil unless frame

      path = frame.dig("source", "path")
      line = frame["line"]
      hit = one_shots.find { |b| b.file == path && b.line == line }
      return nil unless hit

      @breakpoints.delete(hit.number)
      sync_line_breakpoints(hit.file)
      "(one-shot breakpoint ##{hit.number} was hit and removed)"
    end

    def detect_pid(socket_path)
      @pid = nil
      if socket_path && (m = File.basename(socket_path).match(/\Ardbg-(\d+)/))
        @pid = m[1].to_i
        return
      end
      return unless @client.stopped?

      result = @client.evaluate("Process.pid", timeout: 5)["result"]
      @pid = result.to_i if result&.match?(/\A\d+\z/)
    rescue DebugMcp::Error
      @pid = nil
    end

    def safe_stack_trace(levels:)
      @client.stack_trace(levels: levels)
    rescue DebugMcp::Error
      []
    end

    def local_variables_with_self_ref(frame)
      return [[], nil] unless frame

      scopes = @client.scopes(frame["id"])
      local_scope = scopes.find { |s| s["name"].to_s.match?(/local/i) } || scopes.first
      return [[], nil] unless local_scope

      vars = @client.variables(local_scope["variablesReference"])
      self_var = vars.find { |v| v["name"] == "%self" }
      [vars, self_var && self_var["variablesReference"]]
    rescue DebugMcp::Error
      [[], nil]
    end

    def render_variables(vars)
      visible = vars.reject { |v| v["name"].to_s.start_with?("%") }
      return "(no local variables)" if visible.empty?

      visible.map { |v| "#{v['name']} = #{v['value']}#{v['type'] ? " (#{v['type']})" : ""}" }.join("\n")
    end

    def render_instance_variables(self_ref)
      return "(not available)" unless self_ref && self_ref != 0

      vars = @client.variables(self_ref)
      ivars = vars.select { |v| v["name"].to_s.start_with?("@") }
      return "(no instance variables)" if ivars.empty?

      ivars.map { |v| "#{v['name']} = #{v['value']}#{v['type'] ? " (#{v['type']})" : ""}" }.join("\n")
    rescue DebugMcp::Error
      "(not available)"
    end

    # Render the call stack, collapsing runs of framework/gem frames.
    def render_call_stack(frames)
      return "(no frames)" if frames.empty?

      lines = []
      collapsed = 0
      frames.each_with_index do |frame, i|
        path = frame.dig("source", "path") || frame["name"]
        line_no = frame["line"]
        framework = path.to_s.match?(FRAMEWORK_PATH_PATTERN)

        if framework
          collapsed += 1
        else
          lines << "  ... #{collapsed} framework frame(s) ..." if collapsed > 0
          collapsed = 0
          lines << "##{i}  #{frame['name']} at #{path}:#{line_no}"
        end
      end
      lines << "  ... #{collapsed} framework frame(s) ..." if collapsed > 0
      lines.join("\n")
    end

    def source_snippet(path, line, context: 5)
      return nil unless path && line && File.readable?(path)

      lines = File.readlines(path)
      return nil if lines.empty? || line > lines.size

      from = [line - context, 1].max
      to = [line + context, lines.size].min
      width = to.to_s.size
      (from..to).map { |n|
        marker = n == line ? "=>" : "  "
        "#{marker} #{n.to_s.rjust(width)}| #{lines[n - 1].chomp}"
      }.join("\n")
    end

    def raise_terminated!(result)
      raise SessionError.new(
        "Debug session ended. The target process has finished execution.",
        final_output: final_program_output,
      )
    end

    def final_program_output
      out = @client.take_output
      out.empty? ? nil : out
    end

    def read_captured_file(path)
      return nil unless path && File.exist?(path)

      content = File.read(path, encoding: "UTF-8")
      content = content.scrub unless content.valid_encoding?
      content.empty? ? nil : content.strip
    rescue StandardError
      nil
    end

    def cleanup_captured_files
      [@stderr_file, @stdout_file].each do |path|
        File.delete(path) if path && File.exist?(path)
      rescue StandardError
        # ignore
      end
      @stderr_file = nil
      @stdout_file = nil
    end
  end
end
