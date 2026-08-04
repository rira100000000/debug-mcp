# frozen_string_literal: true

require "set"
require_relative "client_cleanup"

module DebugMcp
  class SessionManager
    # Default session timeout: 30 minutes of inactivity
    DEFAULT_TIMEOUT = 30 * 60
    # Reaper interval: check every 60 seconds
    REAPER_INTERVAL = 60
    # How long to remember reaped sessions for diagnostic messages
    RECENTLY_REAPED_TTL = 10 * 60

    SessionInfo = Struct.new(:client, :connected_at, :last_activity_at, :acknowledged_warnings, keyword_init: true)

    attr_reader :timeout

    def initialize(timeout: DEFAULT_TIMEOUT)
      @sessions = {}
      @default_session_id = nil
      @timeout = timeout
      @mutex = Mutex.new
      @reaper_thread = nil
      @breakpoint_specs = [] # Breakpoint commands to restore across sessions
      @recently_reaped = {} # { sid => { reason:, pid:, reaped_at: } }
      start_reaper
    end

    # Connect to a debug session and register it.
    # Cleans up existing sessions with the same sid or same PID to prevent
    # socket leaks when reconnecting to the same process.
    # Accepts an optional block that is passed through to DebugClient#connect
    # as the on_initial_timeout callback (used to wake IO-blocked processes).
    # @param pre_cleanup_port [Integer, nil] TCP port of the debug connection target.
    #   Used to disconnect existing sessions connected to the same port before
    #   establishing a new connection. Essential for TCP/Docker reconnections where
    #   the target PID is unknown until after connecting (unlike Unix sockets where
    #   the PID is encoded in the socket filename).
    def connect(session_id: nil, path: nil, host: nil, port: nil, remote: nil,
                connect_timeout: nil, pre_cleanup_pid: nil, pre_cleanup_port: nil,
                protocol: nil, &on_initial_timeout)
      # Pre-cleanup: disconnect existing sessions for the same PID/session_id/port
      # BEFORE establishing a new connection. The old session's socket occupies
      # the debug gem, so the new connect() would timeout if not cleaned up first.
      pre_cleanup(session_id: session_id, pid: pre_cleanup_pid, port: pre_cleanup_port)

      if protocol.to_s == "dap"
        # remote:false means the debuggee shares this machine's file system
        # (localfs) even over TCP — e.g. run_script's spawned processes.
        localfs = remote.nil? ? nil : !remote
        client = DapSession.connect(path: path, host: host, port: port,
                                    localfs: localfs, connect_timeout: connect_timeout)
        result = { success: true, pid: client.pid, output: client.initial_stop_report }
      else
        client = DebugClient.new
        result = client.connect(path: path, host: host, port: port, remote: remote,
                                connect_timeout: connect_timeout, &on_initial_timeout)
      end

      now = Time.now
      sid = session_id || "session_#{client.pid || "dap-#{client.object_id}"}"

      @mutex.synchronize do
        # Clean up existing session with the same sid (socket leak prevention)
        old_info = @sessions.delete(sid)
        old_info&.client&.disconnect rescue nil

        # Clean up sessions connected to the same PID but with a different sid
        same_pid_sids = @sessions.each_with_object([]) do |(existing_sid, info), acc|
          acc << existing_sid if info.client.pid.to_s == client.pid.to_s
        end
        same_pid_sids.each do |existing_sid|
          info = @sessions.delete(existing_sid)
          info&.client&.disconnect rescue nil
        end

        @sessions[sid] = SessionInfo.new(
          client: client,
          connected_at: now,
          last_activity_at: now,
          acknowledged_warnings: Set.new,
        )
        @default_session_id = sid
      end

      result.merge(session_id: sid)
    end

    # Get the client for a session (also updates last_activity_at)
    def client(session_id = nil)
      @mutex.synchronize do
        sid = session_id || @default_session_id
        raise SessionError, "No active debug session. Use the 'connect' tool first." unless sid

        info = @sessions[sid]
        unless info
          if (reaped = @recently_reaped[sid])
            elapsed = (Time.now - reaped[:reaped_at]).to_i
            reason_msg = case reaped[:reason]
              when :idle_timeout
                "was automatically disconnected after #{format_elapsed(@timeout)} of inactivity"
              when :process_died
                "was removed because the target process (PID #{reaped[:pid]}) exited"
              when :socket_closed
                "was removed because the debug socket connection was lost"
              else
                "was removed"
              end
            raise SessionError,
              "Session '#{sid}' #{reason_msg} (#{format_elapsed(elapsed)} ago). " \
              "Use 'connect' to start a new session."
          end
          raise SessionError, "Session '#{sid}' not found. Use 'list_paused_sessions' to see active sessions."
        end
        raise SessionError, "Session '#{sid}' is disconnected. Use 'connect' to reconnect." unless info.client.connected?

        info.last_activity_at = Time.now
        info.client
      end
    end

    # Disconnect a session
    def disconnect(session_id = nil)
      @mutex.synchronize do
        sid = session_id || @default_session_id
        return unless sid

        info = @sessions.delete(sid)
        info&.client&.disconnect

        if @default_session_id == sid
          @default_session_id = @sessions.keys.first
        end
      end
    end

    # Disconnect all sessions and stop reaper
    # Note: safe to call from trap context (does not use mutex)
    def disconnect_all
      stop_reaper

      # Avoid mutex here so this can be called from signal trap context.
      # At shutdown, thread safety is not a concern.
      has_connect_sessions = false
      @sessions.each_value do |info|
        # DAP sessions: a single fire-and-forget disconnect request makes
        # the debug gem clear all breakpoints and resume the debuggee.
        # write_request_raw avoids Mutex#synchronize (illegal in trap context).
        if info.client.dap?
          unless info.client.wait_thread
            info.client.emergency_disconnect
            has_connect_sessions = true
          end
          next
        end

        # Resume connect sessions (no wait_thread) so the target process
        # doesn't stay stuck at the debugger prompt after we disconnect.
        unless info.client.wait_thread
          socket = info.client.instance_variable_get(:@socket)
          next unless socket && !socket.closed?

          pid = info.client.pid
          # Restore original SIGINT handler (best-effort, raw protocol).
          restore_cmd = "p $_debug_mcp_orig_int ? (trap('INT',$_debug_mcp_orig_int);$_debug_mcp_orig_int=nil;:ok) : nil"
          socket.write("command #{pid} 500 #{restore_cmd}\n".b) rescue nil
          # Delete breakpoints #0-#9 (best-effort) then continue.
          # In signal trap context we can't use send_command, so write raw
          # protocol messages directly to the socket.
          (0..9).reverse_each do |n|
            socket.write("command #{pid} 500 delete #{n}\n".b) rescue nil
          end
          socket.write("command #{pid} 500 c\n".b) rescue nil
          socket.flush rescue nil
          has_connect_sessions = true
        end
      rescue StandardError
        # ignore
      end
      # One sleep for all sessions — give debug gems time to process continue
      sleep 0.3 if has_connect_sessions
      @sessions.each_value do |info|
        if info.client.dap?
          # The disconnect request was already written above; just close.
          # DapSession#disconnect would take a Mutex, which is illegal here.
          info.client.close_socket rescue nil
        else
          info.client.disconnect rescue nil
        end
      end
      @sessions.clear
      @default_session_id = nil
    end

    # Record a breakpoint spec for preservation across sessions.
    # Spec is the debugger command string (e.g., "break file.rb:42", "catch NoMethodError").
    def record_breakpoint(spec)
      @mutex.synchronize do
        @breakpoint_specs << spec unless @breakpoint_specs.include?(spec)
      end
    end

    # Clear all recorded breakpoint specs.
    def clear_breakpoint_specs
      @mutex.synchronize { @breakpoint_specs.clear }
    end

    # Remove breakpoint specs that match a pattern (substring match).
    def remove_breakpoint_specs_matching(pattern)
      @mutex.synchronize do
        @breakpoint_specs.reject! { |s| s.include?(pattern) }
      end
    end

    # Restore recorded breakpoints on a client. Returns an array of results.
    # Specs are stored as console command strings (the shared serialization
    # format across protocols); DAP sessions parse them back into structured
    # DapSession calls, console sessions execute them directly.
    def restore_breakpoints(client)
      specs = @mutex.synchronize { @breakpoint_specs.dup }
      return [] if specs.empty?

      specs.filter_map do |spec|
        output = if client.dap?
          apply_breakpoint_spec_dap(client, spec)[:text]
        else
          client.send_command(spec)
        end
        { spec: spec, output: output.lines.first&.strip }
      rescue DebugMcp::Error => e
        { spec: spec, error: e.message }
      end
    end

    # Interpret a recorded console-format breakpoint spec on a DAP session.
    def apply_breakpoint_spec_dap(client, spec)
      case spec
      when /\Acatch\s+(\S+)\z/
        client.set_catch_breakpoint(::Regexp.last_match(1))
      when /\Abreak\s+(.+?):(\d+)(?:\s+if:\s+(.+))?\z/
        client.set_line_breakpoint(::Regexp.last_match(1), ::Regexp.last_match(2).to_i,
                                   condition: ::Regexp.last_match(3))
      when /\Abreak\s+(\S+)(?:\s+if:\s+(.+))?\z/
        client.set_method_breakpoint(::Regexp.last_match(1), condition: ::Regexp.last_match(2))
      else
        { text: "Error: unrecognized breakpoint spec: #{spec}" }
      end
    end

    # Acknowledge a warning category for a session (suppresses future warnings of this category).
    def acknowledge_warning(session_id, category)
      @mutex.synchronize do
        sid = session_id || @default_session_id
        info = @sessions[sid]
        info&.acknowledged_warnings&.add(category)
      end
    end

    # Get the set of acknowledged warning categories for a session.
    def acknowledged_warnings(session_id = nil)
      @mutex.synchronize do
        sid = session_id || @default_session_id
        info = @sessions[sid]
        info&.acknowledged_warnings || Set.new
      end
    end

    # Clean up sessions whose target process has died or whose socket has disconnected.
    # Returns an array of cleaned-up session info hashes.
    def cleanup_dead_sessions
      cleaned = []
      now = Time.now

      @mutex.synchronize do
        dead_sids = @sessions.each_with_object({}) do |(sid, info), acc|
          unless session_process_alive?(info.client)
            acc[sid] = :process_died
          else
            unless info.client.connected?
              acc[sid] = :socket_closed
            end
          end
        end

        dead_sids.each do |sid, reason|
          info = @sessions.delete(sid)
          cleaned << { session_id: sid, pid: info.client.pid }
          @recently_reaped[sid] = { reason: reason, pid: info.client.pid, reaped_at: now }
          info.client.disconnect
        end

        if dead_sids.key?(@default_session_id)
          @default_session_id = @sessions.keys.first
        end

        cleanup_recently_reaped(now)
      end

      cleaned
    end

    # List active sessions with timing info.
    # When include_client is true, includes a :client reference for
    # additional queries (e.g., current stop location).
    def active_sessions(include_client: false)
      @mutex.synchronize do
        @sessions.map do |sid, info|
          entry = {
            session_id: sid,
            pid: info.client.pid,
            connected: info.client.connected?,
            paused: info.client.paused,
            connected_at: info.connected_at,
            last_activity_at: info.last_activity_at,
            idle_seconds: (Time.now - info.last_activity_at).to_i,
            timeout_seconds: @timeout,
          }
          entry[:client] = info.client if include_client
          entry
        end
      end
    end

    private

    def pre_cleanup(session_id:, pid:, port: nil)
      @mutex.synchronize do
        if session_id
          info = @sessions.delete(session_id)
          info&.client&.disconnect rescue nil
        end
        if pid
          pid_str = pid.to_s
          sids = @sessions.each_with_object([]) do |(sid, info), acc|
            acc << sid if info.client.pid.to_s == pid_str
          end
          sids.each do |sid|
            info = @sessions.delete(sid)
            info&.client&.disconnect rescue nil
          end
        end
        if port
          port_int = port.to_i
          sids = @sessions.each_with_object([]) do |(sid, info), acc|
            acc << sid if info.client.port == port_int
          end
          sids.each do |sid|
            info = @sessions.delete(sid)
            info&.client&.disconnect rescue nil
          end
        end
      end
    end

    def start_reaper
      @reaper_thread = Thread.new do
        loop do
          sleep REAPER_INTERVAL
          reap_stale_sessions
        end
      rescue StandardError
        # Reaper should not crash the server
        retry
      end
      @reaper_thread.name = "debug-mcp-reaper"
    end

    def stop_reaper
      @reaper_thread&.kill
      @reaper_thread = nil
    end

    def reap_stale_sessions
      now = Time.now
      stale = {} # { sid => reason }

      @mutex.synchronize do
        @sessions.each do |sid, info|
          # Remove sessions whose target process has died
          unless session_process_alive?(info.client)
            stale[sid] = :process_died
            next
          end

          # Remove sessions that lost their socket connection
          unless info.client.connected?
            stale[sid] = :socket_closed
            next
          end

          # Remove sessions that have been idle too long
          if (now - info.last_activity_at) > @timeout
            stale[sid] = :idle_timeout
          end
        end

        # Resume target processes before disconnecting, so they don't
        # stay stuck at the debugger prompt after we disconnect.
        stale.each do |sid, reason|
          info = @sessions[sid]
          next unless info

          resume_before_disconnect(info)
          @sessions.delete(sid)
          @recently_reaped[sid] = { reason: reason, pid: info.client.pid, reaped_at: now }
          info.client.disconnect rescue nil
        end

        if stale.key?(@default_session_id)
          @default_session_id = @sessions.keys.first
        end

        cleanup_recently_reaped(now)
      end
    end

    RESUME_DEADLINE = 5

    # Delete all breakpoints and send continue before disconnecting so the
    # target process resumes cleanly. Bounded by a hard deadline to prevent
    # the reaper thread from blocking indefinitely.
    def resume_before_disconnect(info)
      return unless info.client.connected?
      return if info.client.wait_thread # run_script sessions don't need resume
      # DAP: the disconnect call that follows makes the debug gem clear all
      # breakpoints and resume the debuggee — no manual resume needed.
      return if info.client.dap?

      client = info.client

      # If not paused, try repause() to get control back (works for remote/local)
      unless client.paused
        begin
          client.repause(timeout: 3)
        rescue DebugMcp::Error
          # Best-effort
        end

        # For remote clients with listen ports, try HTTP wake to break IO.select
        if !client.paused && client.remote && client.listen_ports&.any?
          begin
            client.wake_io_blocked_process(client.listen_ports.first)
            sleep DebugClient::HTTP_WAKE_SETTLE_TIME
            client.repause(timeout: 5)
          rescue DebugMcp::Error
            # Best-effort
          end
        end
      end

      return unless client.paused # Can't send commands to a running process

      ClientCleanup.cleanup_and_resume(client, deadline: Time.now + RESUME_DEADLINE)
    rescue StandardError
      # Best-effort: don't let resume failure prevent cleanup
    end

    # Liveness for a session's target process. Remote sessions (different
    # PID namespace — Docker etc.) cannot be signalled from the host, and
    # their reported PID may collide with an unrelated host process, so
    # socket liveness (checked separately) is the only authority for them.
    def session_process_alive?(client)
      return true if client.respond_to?(:remote) && client.remote

      process_alive?(client.pid)
    end

    def process_alive?(pid)
      return false unless pid

      Process.kill(0, pid.to_i)
      true
    rescue Errno::EPERM
      # EPERM means the process exists but we lack permission to signal it.
      # Common for Docker containers (PID 1 in container namespace maps to a
      # different process on the host) or processes owned by other users.
      true
    rescue Errno::ESRCH
      # ESRCH means no process with this PID exists.
      false
    end

    def cleanup_recently_reaped(now)
      @recently_reaped.delete_if { |_, v| (now - v[:reaped_at]) > RECENTLY_REAPED_TTL }
    end

    def format_elapsed(seconds)
      if seconds < 60
        "#{seconds}s"
      elsif seconds < 3600
        "#{seconds / 60}m"
      else
        "#{seconds / 3600}h #{(seconds % 3600) / 60}m"
      end
    end
  end
end
