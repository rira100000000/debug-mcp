# frozen_string_literal: true

require "mcp"
require_relative "dap_tool_support"
require "net/http"
require "securerandom"
require "uri"
require "json"
require_relative "../rails_helper"
require_relative "../notifications_subscriber"
require_relative "../event_formatter"

module DebugMcp
  module Tools
    class TriggerRequest < MCP::Tool
      DEFAULT_TIMEOUT = 30
      HTTP_BREAKPOINT_TIMEOUT = 300
      HTTP_JOIN_TIMEOUT = 5

      description "[Entry Point] Send an HTTP request to a Rails app running under the debugger. " \
                  "If a breakpoint is set, execution pauses there and you can inspect the state. " \
                  "If no breakpoint is hit, the HTTP response is returned. " \
                  "Use this with 'set_breakpoint' to debug specific Rails controller actions. " \
                  "IMPORTANT: This tool automatically resumes the paused process before sending the request. " \
                  "You do NOT need to call 'continue_execution' first — just set your breakpoints, then call this tool. " \
                  "For non-GET requests to Rails, CSRF protection is automatically disabled during the request."

      annotations(
        title: "Trigger HTTP Request",
        read_only_hint: false,
        destructive_hint: false,
        open_world_hint: true,
      )

      input_schema(
        properties: {
          method: {
            type: "string",
            enum: ["GET", "POST", "PUT", "PATCH", "DELETE"],
            description: "HTTP method",
          },
          url: {
            type: "string",
            description: "Request URL (e.g., 'http://localhost:3000/users/1')",
          },
          headers: {
            type: "object",
            description: "HTTP headers as key-value pairs",
          },
          body: {
            type: "string",
            description: "Request body (for POST/PUT/PATCH). JSON bodies are auto-detected.",
          },
          cookies: {
            type: "object",
            description: "Cookies to send as key-value pairs (e.g., {\"_session_id\": \"abc123\"})",
          },
          skip_csrf: {
            type: "boolean",
            description: "Control CSRF handling: true=always disable, false=never disable, omit=auto-detect Rails",
          },
          timeout: {
            type: "integer",
            description: "Request timeout in seconds (default: #{DEFAULT_TIMEOUT})",
          },
          session_id: {
            type: "string",
            description: "Debug session ID to monitor for breakpoint hits (uses default if omitted)",
          },
          event_limits: {
            type: "object",
            description: "Override the per-category event count limits in the structured 'Rails Events' " \
                         "section. Partial overrides supported. Keys: sql, render, cache, job, logger. " \
                         "Pass null for a key to disable its limit. " \
                         "Defaults: sql=30, render=20, cache=20, job=unlimited, logger=50. " \
                         "Example: {\"sql\": 100, \"render\": null}",
          },
          include_debug_eval: {
            type: "boolean",
            description: "Include events triggered by debug-mcp's own evaluate_code / inspect_object calls " \
                         "(tagged source: :debug_eval). Defaults to false — debugger-driven SQL is hidden " \
                         "to keep the request view focused on application execution. " \
                         "Set true when you want to see what the debugger touched.",
          },
        },
        required: ["method", "url"],
      )

      class << self
        MAX_LOG_BYTES = 4000

        def call(method:, url:, headers: {}, body: nil, cookies: nil, skip_csrf: nil,
                 timeout: nil, session_id: nil, event_limits: nil, include_debug_eval: false,
                 server_context:)
          manager = server_context[:session_manager]
          timeout_sec = timeout || DEFAULT_TIMEOUT
          formatter_limits = resolve_event_limits(event_limits)

          # Auto-detect Content-Type if body is present and no Content-Type header set
          headers = (headers || {}).dup
          if body && !headers.any? { |k, _| k.to_s.downcase == "content-type" }
            headers["Content-Type"] = detect_content_type(body)
          end

          # Build Cookie header from cookies hash
          if cookies && !cookies.empty?
            cookie_str = cookies.map { |k, v| "#{k}=#{v}" }.join("; ")
            existing = headers.find { |k, _| k.to_s.downcase == "cookie" }
            if existing
              headers[existing[0]] = "#{existing[1]}; #{cookie_str}"
            else
              headers["Cookie"] = cookie_str
            end
          end

          # Inject a request ID so we can correlate Notifications events with this request.
          # Rails (ActionDispatch::RequestId middleware) honors X-Request-Id if present.
          request_id = SecureRandom.uuid
          unless headers.any? { |k, _| k.to_s.downcase == "x-request-id" }
            headers["X-Request-Id"] = request_id
          end

          # CSRF handling: disable forgery protection for non-GET requests on Rails
          csrf_disabled = false
          client = nil
          log_capture = nil
          subscriber_ready = false
          begin
            client = manager.client(session_id)
            if DapToolSupport.dap_session?(client)
              return call_dap(client, method: method, url: url, headers: headers, body: body,
                              timeout_sec: timeout_sec, request_id: request_id, skip_csrf: skip_csrf,
                              formatter_limits: formatter_limits, include_debug_eval: include_debug_eval)
            end
            # Recover paused state if a previous timeout left @paused=false
            # while the process is actually still paused in the debugger.
            begin
              client.auto_repause!
            rescue DebugMcp::Error
              # Best-effort: proceed with current paused state
            end
            # Only send debug commands if the process is paused (at an input prompt).
            # After a continue_execution timeout, the process is running and sending
            # commands would violate the debug protocol, causing connection loss.
            if client.paused
              if method != "GET" && should_disable_csrf?(skip_csrf, client)
                csrf_disabled = temporarily_disable_csrf(client)
              end
              # Inject the Notifications subscriber lazily (idempotent).
              subscriber_ready = NotificationsSubscriber.install(client)
              # Snapshot log file position before request for Rails log capture
              log_capture = start_log_capture(client)
            end
          rescue DebugMcp::SessionError
            client = nil
          end

          begin
            response = if client&.connected?
              handle_with_debug_session(client, method, url, headers, body, timeout_sec)
            else
              handle_without_session(method, url, headers, body, timeout_sec)
            end

            response = append_captured_logs(response, log_capture)
            append_notifications_events(response, client, request_id, subscriber_ready,
                                        limits: formatter_limits,
                                        include_debug_eval: include_debug_eval)
          ensure
            # Only restore CSRF when the process is paused (at a breakpoint).
            # If the process is running (interrupted/timeout), sending commands
            # would corrupt the debug protocol and cause session disconnection.
            if csrf_disabled && client&.connected? && client.paused
              restore_csrf(client)
            end
          end
        rescue StandardError => e
          MCP::Tool::Response.new([{ type: "text", text: "Error: #{e.class}: #{e.message}" }])
        end

        private

        # Escape target for signal-trap-context attaches: stopping here puts
        # the request thread in normal context BEFORE start_processing fires,
        # so the event subscriber catches the request from its beginning.
        DAP_ESCAPE_METHOD = "ActionController::Metal#dispatch"
        # How long to wait for the escape breakpoint to appear in the
        # breakpoint listing (the `,break` passthrough output is async).
        ESCAPE_ARM_TIMEOUT = 4

        # DAP path. Same shape as the console flow — CSRF handling, event
        # subscriber, log capture, concurrent HTTP + wait-for-stop — but the
        # eval-based pieces go through DapSession/protocol-aware helpers and
        # the stop is observed as a DAP stopped event instead of parsed text.
        def call_dap(session, method:, url:, headers:, body:, timeout_sec:, request_id:,
                     skip_csrf:, formatter_limits:, include_debug_eval:)
          csrf_disabled = false
          log_capture = nil
          subscriber_ready = false
          escape_armed = false
          want_csrf = method != "GET"

          # A running process can't be prepared (CSRF toggle, subscriber, log
          # snapshot all need a paused debuggee) — pause it first, same as the
          # console path's auto_repause!. Best-effort: proceed unpaused if the
          # process can't be stopped.
          unless session.paused
            begin
              session.auto_repause!
            rescue DebugMcp::Error
              nil
            end
          end

          if session.paused
            log_capture = start_log_capture(session) # file-based; trap-safe evals only

            if RailsHelper.rails?(session) && session.in_trap_context?
              # Trap context (SIGURG attach-pause): installing the subscriber
              # or toggling CSRF would trip thread restrictions (Zeitwerk's
              # const_added mutex etc.). Arm a temporary dispatch breakpoint —
              # this very request escapes to normal context where the setup
              # runs, then execution continues to the user's breakpoints.
              escape_armed = dap_arm_escape_breakpoint(session)
            end

            unless escape_armed
              csrf_disabled = dap_disable_csrf(session) if want_csrf && should_disable_csrf?(skip_csrf, session)
              subscriber_ready = NotificationsSubscriber.install(session)
            end
          end

          http_holder = { response: nil, error: nil, done: false }
          http_thread = start_http_thread(method, url, headers, body, HTTP_BREAKPOINT_TIMEOUT, http_holder)

          result = if session.paused
            session.continue_execution(timeout: timeout_sec) { http_holder[:done] }
          else
            session.wait_for_stop(timeout: timeout_sec) { http_holder[:done] }
          end

          if escape_armed && result[:type] == :stopped
            # First stop after arming — normal context. Run the deferred
            # setup, drop the temporary breakpoint, and if this stop is the
            # escape itself (not a user breakpoint), continue to the real one.
            subscriber_ready = NotificationsSubscriber.install(session)
            csrf_disabled = dap_disable_csrf(session) if want_csrf && should_disable_csrf?(skip_csrf, session)
            at_escape_stop = dap_escape_stop?(session)
            dap_disarm_escape_breakpoint(session)
            escape_armed = false

            if at_escape_stop
              result = session.continue_execution(timeout: timeout_sec) { http_holder[:done] }
            end
          end

          # Fallback retry (e.g. arming failed in trap context): a stop runs
          # in normal context, so install works from here on.
          if !subscriber_ready && result[:type] == :stopped && session.paused
            subscriber_ready = NotificationsSubscriber.install(session)
          end

          response = build_dap_result_response(session, result, method, url,
                                               http_thread, http_holder, timeout_sec,
                                               request_id: request_id,
                                               event_limits: formatter_limits,
                                               include_debug_eval: include_debug_eval)
          response = append_captured_logs(response, log_capture)
          append_notifications_events(response, session, request_id, subscriber_ready,
                                      limits: formatter_limits,
                                      include_debug_eval: include_debug_eval)
        rescue DebugMcp::Error => e
          MCP::Tool::Response.new([{ type: "text", text: "Error: #{e.message}" }])
        ensure
          # Never leave the temporary dispatch breakpoint behind (it would
          # stop every future request). Only possible while paused.
          if escape_armed && session.connected? && session.paused
            dap_disarm_escape_breakpoint(session)
          end
          if csrf_disabled && session.connected? && session.paused
            dap_restore_csrf(session)
          end
        end

        # Register the temporary escape breakpoint through the `,break`
        # passthrough (breakpoint registration runs in the debug gem's
        # session thread — safe even in trap context). Returns true on success.
        #
        # The passthrough is asynchronous — the drained output of `break` can
        # be empty even though the breakpoint was (or is about to be)
        # registered (same race as ADR-0011). The breakpoint listing is the
        # authority: poll it until the escape entry appears. Arming must be
        # confirmed BEFORE the HTTP request fires, or the request can pass
        # dispatch without stopping and the deferred CSRF/subscriber setup
        # never runs.
        def dap_arm_escape_breakpoint(session)
          output = session.run_debug_command("break #{DAP_ESCAPE_METHOD}")
          return true if output.lines.first&.match?(/BP - Method/)

          deadline = Time.now + ESCAPE_ARM_TIMEOUT
          loop do
            listing = session.run_debug_command("info breakpoints")
            return true if listing.each_line.any? { |l| l.include?("BP - Method") && l.include?(DAP_ESCAPE_METHOD) }
            return false if Time.now >= deadline

            sleep 0.2
          end
        rescue DebugMcp::Error
          false
        end

        def dap_disarm_escape_breakpoint(session)
          output = session.run_debug_command("info breakpoints")
          output.each_line do |line|
            next unless line.include?("BP - Method") && line.include?(DAP_ESCAPE_METHOD)
            next unless (m = line.match(/#(\d+)/))

            session.run_debug_command("delete #{m[1]}")
            return true
          end
          false
        rescue DebugMcp::Error
          false
        end

        # True when the current stop is at the escape breakpoint itself.
        def dap_escape_stop?(session)
          frame = session.client.stack_trace(levels: 1).first
          return false unless frame

          frame["name"].to_s.include?("dispatch") &&
            frame.dig("source", "path").to_s.include?("action_controller")
        rescue DebugMcp::Error
          false
        end

        def build_dap_result_response(session, result, method, url, http_thread, http_holder, timeout,
                                      request_id: nil, event_limits: nil, include_debug_eval: false)
          case result[:type]
          when :stopped
            handled = session.handle_stop_outcome(result)
            # Save pending HTTP info so continue_execution can retrieve the
            # response — and the request's remaining Rails Events: the events
            # rendered below (up to this stop) are high-watermarked in
            # :last_event_ts by append_notifications_events, and continue
            # appends only what happened after it.
            session.pending_http = { thread: http_thread, holder: http_holder,
                                     method: method, url: url, started_at: Time.now,
                                     request_id: request_id, event_limits: event_limits,
                                     include_debug_eval: include_debug_eval,
                                     last_event_ts: 0.0 }
            text = "HTTP #{method} #{url} — request sent.\n\n" \
                   "Breakpoint hit:\n#{handled[:text]}\n\n" \
                   "The request is paused at the breakpoint. " \
                   "Use 'get_context' to inspect variables, " \
                   "then 'continue_execution' to let the request complete and see the HTTP response."
            MCP::Tool::Response.new([{ type: "text", text: text }])

          when :terminated
            http_thread.join(HTTP_JOIN_TIMEOUT)
            text = session.build_exit_text("The server process exited during the request.")
            if http_holder[:response]
              text += "\n\n#{format_response(http_holder[:response])}"
            elsif http_holder[:error]
              text += "\n\nHTTP error: #{http_holder[:error].message}"
            end
            MCP::Tool::Response.new([{ type: "text", text: text }])

          when :interrupted
            # HTTP completed without hitting a breakpoint
            http_thread.join(HTTP_JOIN_TIMEOUT)
            build_http_done_response(method, url, http_holder, repaused: dap_repause(session))

          else # :timeout
            http_thread.join(HTTP_JOIN_TIMEOUT)
            if http_holder[:done]
              build_http_done_response(method, url, http_holder, repaused: dap_repause(session))
            else
              recovery_note = dap_repause(session) ? "Recovery: Successfully re-paused the process. " \
                "You can set breakpoints and retry, or use 'disconnect' to detach.\n\n" : ""
              text = "HTTP #{method} #{url}\n\n" \
                     "No breakpoint was hit and the request has not completed after #{timeout}s.\n" \
                     "Possible causes:\n" \
                     "  - No breakpoints are set on the code path for this request\n" \
                     "  - The URL may be incorrect (check the path and port)\n" \
                     "  - The server may be processing a long-running operation\n\n"
              text += recovery_note
              text += dap_breakpoint_diagnostics(session)
              MCP::Tool::Response.new([{ type: "text", text: text }])
            end
          end
        end

        def dap_disable_csrf(session)
          result = session.eval_expression(
            "defined?(ActionController::Base) && ActionController::Base.allow_forgery_protection",
          )
          return false unless result == "true"

          session.eval_expression("ActionController::Base.allow_forgery_protection = false; nil")
          true
        rescue DebugMcp::Error
          false
        end

        def dap_restore_csrf(session)
          session.eval_expression("ActionController::Base.allow_forgery_protection = true; nil")
        rescue DebugMcp::Error
          # Best-effort: session may have ended
        end

        # Bring the session back to a stopped state after the HTTP request
        # completed with no breakpoint hit. Returns true when paused.
        def dap_repause(session)
          return true if session.paused

          session.ensure_stopped!
          session.paused
        rescue DebugMcp::Error
          false
        end

        def dap_breakpoint_diagnostics(session)
          return RUNNING_DIAGNOSTICS_HINT unless session.connected? && session.paused

          if session.breakpoint_count.zero?
            "Current breakpoints: (none set)\n" \
            "Hint: Use 'set_breakpoint' to add a breakpoint before calling trigger_request.\n"
          else
            "Current breakpoints:\n#{session.breakpoints_text}\n\n" \
            "Verify that the breakpoint file paths match your request's code path.\n"
          end
        rescue DebugMcp::Error
          RUNNING_DIAGNOSTICS_HINT
        end

        def handle_with_debug_session(client, method, url, headers, body, timeout)
          http_holder = { response: nil, error: nil, done: false }

          if client.paused
            # Start HTTP request in a background thread (concurrent with continue).
            # Use a long HTTP timeout so the request survives while the user
            # investigates at a breakpoint (the BP wait timeout is separate).
            http_thread = start_http_thread(method, url, headers, body, HTTP_BREAKPOINT_TIMEOUT, http_holder)

            pending_output = client.ensure_paused(timeout: 2)

            if pending_output&.include?("Stop by")
              return build_breakpoint_response(client, method, url, pending_output,
                                               http_thread: http_thread, http_holder: http_holder)
            end

            # Process is confirmed paused. Resume and wait for breakpoint.
            # The HTTP request (sent concurrently) will trigger the breakpoint.
            result = client.continue_and_wait(timeout: timeout) { http_holder[:done] }
          else
            # Process is running (e.g., after continue_execution timeout).
            # Start HTTP request, then wait for the breakpoint to be hit.
            http_thread = start_http_thread(method, url, headers, body, HTTP_BREAKPOINT_TIMEOUT, http_holder)
            result = client.wait_for_breakpoint(timeout: timeout) { http_holder[:done] }
          end

          handle_debug_result(result, client, method, url, http_thread, http_holder, timeout)
        rescue DebugMcp::SessionError, DebugMcp::ConnectionError => e
          # Debug session died — wait for HTTP response
          http_thread&.join(timeout)
          if http_holder[:done] && http_holder[:response]
            text = "Debug session lost: #{e.message}\n\n#{format_response(http_holder[:response])}"
          elsif http_holder[:done] && http_holder[:error]
            text = "Debug session lost: #{e.message}\nHTTP error: #{http_holder[:error].message}"
          else
            text = "Error: #{e.message}"
          end
          MCP::Tool::Response.new([{ type: "text", text: text }])
        end

        def handle_without_session(method, url, headers, body, timeout)
          response = send_http_request(method, url, headers, body, timeout)
          text = format_response(response)
          MCP::Tool::Response.new([{ type: "text", text: text }])
        rescue StandardError => e
          MCP::Tool::Response.new([{ type: "text", text: "Request error: #{e.message}" }])
        end

        def handle_debug_result(result, client, method, url, http_thread, http_holder, timeout)
          case result[:type]
          when :breakpoint
            build_breakpoint_response(client, method, url, result[:output],
                                      http_thread: http_thread, http_holder: http_holder)

          when :interrupted
            # HTTP response triggered the interrupt — wait for thread to finish
            http_thread.join(HTTP_JOIN_TIMEOUT)
            repaused = attempt_repause_after_no_hit(client)
            build_http_done_response(method, url, http_holder, repaused: repaused)

          when :timeout, :timeout_with_output
            # Neither breakpoint nor HTTP response in time
            http_thread.join(HTTP_JOIN_TIMEOUT) # Give HTTP a bit more time
            if http_holder[:done]
              repaused = attempt_repause_after_no_hit(client)
              build_http_done_response(method, url, http_holder, repaused: repaused)
            else
              recovery_note = attempt_timeout_recovery(client)
              text = "HTTP #{method} #{url}\n\n" \
                     "No breakpoint was hit and the request has not completed after #{timeout}s.\n" \
                     "Possible causes:\n" \
                     "  - No breakpoints are set on the code path for this request\n" \
                     "  - The URL may be incorrect (check the path and port)\n" \
                     "  - The server may be processing a long-running operation\n" \
                     "  - The 'c' command may not have been processed by the debug gem\n\n"
              text += recovery_note unless recovery_note.empty?
              text += breakpoint_diagnostics(client)
              MCP::Tool::Response.new([{ type: "text", text: text }])
            end
          end
        end

        def build_breakpoint_response(client, method, url, bp_output,
                                      http_thread: nil, http_holder: nil)
          client.cleanup_one_shot_breakpoints(bp_output)
          bp_output = StopEventAnnotator.annotate_breakpoint_hit(bp_output)
          bp_output = StopEventAnnotator.enrich_stop_context(bp_output, client)

          # Save pending HTTP info so continue_execution can retrieve the response
          if http_thread && http_holder
            client.pending_http = { thread: http_thread, holder: http_holder,
                                    method: method, url: url, started_at: Time.now }
          end

          text = "HTTP #{method} #{url} — request sent.\n\n" \
                 "Breakpoint hit:\n#{bp_output}\n\n" \
                 "The request is paused at the breakpoint. " \
                 "Use 'get_context' to inspect variables, " \
                 "then 'continue_execution' to let the request complete and see the HTTP response."
          MCP::Tool::Response.new([{ type: "text", text: text }])
        end

        RUNNING_HINT = "The process is now running — to debug further, " \
                       "set breakpoints and use 'trigger_request' again, " \
                       "or use 'connect' to reconnect (current session will be replaced)."

        REPAUSED_HINT = "The process has been re-paused. " \
                        "You can set breakpoints, evaluate code, or use 'trigger_request' again."

        RUNNING_DIAGNOSTICS_HINT = "The process is running and cannot be inspected directly.\n" \
                                   "To retry: verify breakpoint paths with 'set_breakpoint', then call 'trigger_request' again.\n" \
                                   "If the process seems stuck, use 'disconnect' to detach and 'connect' to re-attach.\n"

        def build_http_done_response(method, url, http_holder, repaused: false)
          hint = repaused ? REPAUSED_HINT : RUNNING_HINT
          if http_holder[:error]
            text = "HTTP #{method} #{url}\n\nRequest error: #{http_holder[:error].message}\n\n#{hint}"
          elsif http_holder[:response]
            text = "HTTP #{method} #{url}\n\nNo breakpoint hit. #{hint}\n\n#{format_response(http_holder[:response])}"
          else
            text = "HTTP #{method} #{url}\n\nUnexpected state: request completed without response.\n\n#{hint}"
          end
          MCP::Tool::Response.new([{ type: "text", text: text }])
        end

        def detect_content_type(body)
          stripped = body.strip
          if stripped.start_with?("{") || stripped.start_with?("[")
            "application/json"
          else
            "application/x-www-form-urlencoded"
          end
        end

        def should_disable_csrf?(skip_csrf, client)
          return skip_csrf unless skip_csrf.nil?

          # Auto-detect: disable if connected to a Rails app
          RailsHelper.rails?(client)
        end

        def temporarily_disable_csrf(client)
          result = client.send_command(
            "p defined?(ActionController::Base) && ActionController::Base.allow_forgery_protection",
          )
          cleaned = result.strip.sub(/\A=> /, "")
          return false unless cleaned == "true"

          client.send_command("ActionController::Base.allow_forgery_protection = false")
          true
        rescue DebugMcp::Error
          false
        end

        def restore_csrf(client)
          client.send_command("ActionController::Base.allow_forgery_protection = true")
        rescue DebugMcp::Error
          # Best-effort: session may have ended
        end

        def format_response(resp)
          parts = []
          status = resp[:status]
          parts << "HTTP #{status}"

          # Show redirect location prominently
          headers = resp[:headers] || {}
          location = headers["location"]&.first
          parts << "Location: #{location}" if location

          # Show Set-Cookie headers
          set_cookies = headers["set-cookie"]
          if set_cookies && !set_cookies.empty?
            parts << "Set-Cookie: #{set_cookies.join("; ")}"
          end

          parts << ""

          # Format body based on content type
          body = resp[:body]
          content_type = headers["content-type"]&.first || ""

          if body.nil? || body.empty?
            parts << "(empty body)"
          elsif content_type.include?("application/json")
            parts << format_json_body(body)
          elsif content_type.include?("text/html")
            parts << format_html_body(body)
          else
            parts << body
          end

          parts.join("\n")
        end

        def format_json_body(body)
          parsed = JSON.parse(body)
          JSON.pretty_generate(parsed)
        rescue JSON::ParserError
          body
        end

        def format_html_body(body)
          parts = []
          parts << "Content-Length: #{body.bytesize}"

          # Extract title
          if (match = body.match(/<title[^>]*>(.*?)<\/title>/im))
            parts << "Title: #{match[1].strip}"
          end

          # Strip tags and extract text content
          text = body.gsub(/<script[^>]*>.*?<\/script>/im, " ")
                     .gsub(/<style[^>]*>.*?<\/style>/im, " ")
                     .gsub(/<[^>]+>/, " ")
                     .gsub(/&nbsp;/, " ")
                     .gsub(/&amp;/, "&")
                     .gsub(/&lt;/, "<")
                     .gsub(/&gt;/, ">")
                     .gsub(/&quot;/, '"')
                     .gsub(/&#\d+;/, "")
                     .gsub(/\s+/, " ")
                     .strip

          if text.empty?
            parts << "Body: (no text content)"
          elsif text.length > 500
            parts << "Body text (first 500 chars):\n#{text[0, 500]}..."
          else
            parts << "Body text:\n#{text}"
          end

          parts.join("\n")
        end

        # Attempt to re-pause the process after HTTP completed with no breakpoint hit.
        # Returns true if the process was successfully re-paused, false otherwise.
        def attempt_repause_after_no_hit(client)
          return false unless client&.connected?
          return true if client.paused # Already paused

          client.auto_repause!
          client.paused
        rescue DebugMcp::Error
          false
        end

        # Attempt to recover the session after a double timeout
        # (both breakpoint wait and HTTP request timed out).
        # Tries auto_repause! to re-establish control of the process.
        # Returns a recovery note string (may be empty).
        def attempt_timeout_recovery(client)
          return "" unless client&.connected?
          return "" if client.paused # Already paused, no recovery needed

          client.auto_repause!
          "Recovery: Successfully re-paused the process. " \
          "You can set breakpoints and retry, or use 'disconnect' to detach.\n\n"
        rescue DebugMcp::Error
          ""
        end

        # Build diagnostic info about current breakpoints for timeout/no-hit messages.
        def breakpoint_diagnostics(client)
          return RUNNING_DIAGNOSTICS_HINT unless client&.connected? && client.paused

          bp_list = client.send_command("info breakpoints")
          cleaned = bp_list.strip
          if cleaned.empty? || cleaned.include?("No breakpoints")
            "Current breakpoints: (none set)\n" \
            "Hint: Use 'set_breakpoint' to add a breakpoint before calling trigger_request.\n"
          else
            "Current breakpoints:\n#{cleaned}\n\n" \
            "Verify that the breakpoint file paths match your request's code path.\n"
          end
        rescue DebugMcp::Error
          RUNNING_DIAGNOSTICS_HINT
        end

        # Snapshot the Rails log file position before the request.
        # Returns { path:, position: } or nil if not available.
        def start_log_capture(client)
          return nil unless RailsHelper.rails?(client)

          log_path = RailsHelper.log_file_path(client)
          return nil unless log_path && File.exist?(log_path)

          { path: log_path, position: File.size(log_path) }
        rescue StandardError
          nil
        end

        # Query the Notifications subscriber buffer for events tied to this request
        # and append a structured section to the response. Best-effort: returns the
        # response unchanged if the subscriber is unavailable or the client is not
        # paused (we cannot send_command on a running process).
        def append_notifications_events(response, client, request_id, subscriber_ready,
                                        limits: EventFormatter::DEFAULT_LIMITS, include_debug_eval: false)
          return response unless subscriber_ready
          return response unless client&.connected? && client.paused

          pending = client.respond_to?(:pending_http) ? client.pending_http : nil
          watermark = pending && pending[:request_id] == request_id ? pending : nil
          formatted = formatted_events_text(client, request_id,
                                            limits: limits, include_debug_eval: include_debug_eval,
                                            watermark: watermark)
          return response unless formatted

          existing = response.content.first
          return response unless existing.is_a?(Hash) && existing[:type] == "text"

          updated_text = existing[:text] + "\n\n--- Rails Events ---\n" + formatted
          MCP::Tool::Response.new([{ type: "text", text: updated_text }])
        rescue StandardError
          response
        end

        # Fetch and format the request's events. When since_ts is given, only
        # events after it are included (the delta since the last render).
        # When a watermark hash is given, its :last_event_ts is raised to the
        # newest fetched timestamp so the next render starts there.
        # Returns the formatted text, or nil when there is nothing to show.
        def formatted_events_text(client, request_id, limits: EventFormatter::DEFAULT_LIMITS,
                                  include_debug_eval: false, since_ts: nil, watermark: nil)
          events = NotificationsSubscriber.fetch_by_request_id(client, request_id)
          return nil if events.nil? || events.empty?

          if watermark
            max_ts = events.map { |e| e[:timestamp].to_f }.max
            watermark[:last_event_ts] = [watermark[:last_event_ts].to_f, max_ts].max
          end

          events = events.select { |e| e[:timestamp].to_f > since_ts } if since_ts
          return nil if events.empty?

          formatted = EventFormatter.format(events, limits: limits, include_debug_eval: include_debug_eval)
          formatted.nil? || formatted.empty? ? nil : formatted
        end

        # Merge user-supplied event_limits hash into the DEFAULT_LIMITS.
        # Accepts both symbol and string keys. Returns a fully-populated hash
        # suitable for EventFormatter.format.
        def resolve_event_limits(overrides)
          return EventFormatter::DEFAULT_LIMITS if overrides.nil? || overrides.empty?

          result = EventFormatter::DEFAULT_LIMITS.dup
          overrides.each do |k, v|
            key = k.to_sym
            next unless result.key?(key)
            # Accept nil (no limit), integers, and other numerics; coerce strings if possible.
            result[key] = case v
                          when nil then nil
                          when Integer then v
                          when String then (Integer(v, exception: false) || result[key])
                          else result[key]
                          end
          end
          result.freeze
        end

        # Read new log entries since the snapshot and append to the response.
        def append_captured_logs(response, log_capture)
          return response unless log_capture

          logs = read_log_diff(log_capture[:path], log_capture[:position])
          return response if logs.nil? || logs.empty?

          # Append log section to the existing response text
          existing = response.content.first
          return response unless existing.is_a?(Hash) && existing[:type] == "text"

          log_section = "\n\n--- Server Log ---\n#{logs}"
          updated_text = existing[:text] + log_section
          MCP::Tool::Response.new([{ type: "text", text: updated_text }])
        end

        # Read log file content from a saved position.
        # Returns the new log content (truncated if too long) or nil.
        def read_log_diff(log_path, start_position)
          return nil unless File.exist?(log_path)

          current_size = File.size(log_path)
          return nil if current_size <= start_position

          bytes_to_read = current_size - start_position
          content = File.binread(log_path, bytes_to_read, start_position)
          content = content.encode("UTF-8", invalid: :replace, undef: :replace, replace: "?")
          content.strip!
          return nil if content.empty?

          if content.length > MAX_LOG_BYTES
            content = content[0, MAX_LOG_BYTES] + "\n... (log truncated, #{bytes_to_read} bytes total)"
          end

          content
        rescue StandardError
          nil
        end

        def start_http_thread(method, url, headers, body, timeout, http_holder)
          Thread.new do
            http_holder[:response] = send_http_request(method, url, headers, body, timeout)
          rescue StandardError => e
            http_holder[:error] = e
          ensure
            http_holder[:done] = true
          end
        end

        def send_http_request(method, url, headers, body, timeout)
          uri = URI.parse(url)
          http = Net::HTTP.new(uri.host, uri.port)
          http.open_timeout = timeout
          http.read_timeout = timeout
          http.use_ssl = uri.scheme == "https"

          request_class = {
            "GET" => Net::HTTP::Get,
            "POST" => Net::HTTP::Post,
            "PUT" => Net::HTTP::Put,
            "PATCH" => Net::HTTP::Patch,
            "DELETE" => Net::HTTP::Delete,
          }[method]

          request = request_class.new(uri)
          headers.each { |k, v| request[k] = v } if headers
          request.body = body if body

          response = http.request(request)

          {
            status: "#{response.code} #{response.message}",
            headers: response.to_hash,
            body: response.body&.force_encoding("UTF-8"),
          }
        end
      end
    end
  end
end
