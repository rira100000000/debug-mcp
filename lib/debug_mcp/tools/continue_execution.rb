# frozen_string_literal: true

require "mcp"
require_relative "dap_tool_support"
require_relative "../event_formatter"

module DebugMcp
  module Tools
    class ContinueExecution < MCP::Tool
      description "[Control] Resume execution of the paused Ruby process. " \
                  "Continues until the next breakpoint is hit or the program finishes. " \
                  "If the program exits, the final output including any exception details will be returned. " \
                  "When a trigger_request left an HTTP request in flight, its response and the " \
                  "request's remaining Rails Events (since the breakpoint) are appended on completion. " \
                  "Use 'finish' to run until the current method/block returns instead. " \
                  "Tip: To catch exceptions before they crash the process, use " \
                  "set_breakpoint(exception_class: 'NoMethodError') before continuing."

      annotations(
        title: "Continue Execution",
        read_only_hint: false,
        destructive_hint: false,
        open_world_hint: false,
      )

      input_schema(
        properties: {
          session_id: {
            type: "string",
            description: "Debug session ID (uses default session if omitted)",
          },
        },
      )

      HTTP_JOIN_TIMEOUT = 10

      class << self
        def call(session_id: nil, server_context:)
          client = server_context[:session_manager].client(session_id)

          if DapToolSupport.dap_session?(client)
            return call_dap(client, server_context)
          end

          # Check breakpoint existence before continuing (for timeout message)
          has_breakpoints = check_breakpoints(client)

          # Retrieve and clear pending HTTP info before continuing
          pending = client.pending_http
          client.pending_http = nil if pending

          output = if pending
            client.send_continue { pending[:holder][:done] }
          else
            client.send_continue
          end

          # The debug gem may send an `input` prompt just before the process exits
          # (e.g., on a return event from the main script). When output is empty,
          # check if the process has actually exited.
          if output.strip.empty? && client.process_finished?
            text = DebugMcp::ExitMessageBuilder.build_exit_message(
              "Program finished execution.", output, client,
            )
            text = append_http_response(text, pending)
            return MCP::Tool::Response.new([{ type: "text", text: text }])
          end

          client.cleanup_one_shot_breakpoints(output)
          output = DebugMcp::StopEventAnnotator.annotate_breakpoint_hit(output)
          output = DebugMcp::StopEventAnnotator.enrich_stop_context(output, client)

          text = "Execution resumed.\n\n#{output}"
          text = append_http_response(text, pending)
          MCP::Tool::Response.new([{ type: "text", text: text }])
        rescue DebugMcp::SessionError => e
          text = if e.message.include?("session ended") || e.message.include?("finished execution")
            DebugMcp::ExitMessageBuilder.build_exit_message("Program finished execution.", e.final_output, client)
          else
            "Error: #{e.message}"
          end
          text = append_http_response(text, pending)
          MCP::Tool::Response.new([{ type: "text", text: text }])
        rescue DebugMcp::TimeoutError
          text = if has_breakpoints
            ">>> PROCESS STATE: RUNNING (not paused) <<<\n\n" \
            "No breakpoint was hit within the timeout period.\n\n" \
            "Next steps:\n" \
            "1. set_breakpoint on a specific code path\n" \
            "2. trigger_request to send an HTTP request (auto-resumes)\n" \
            "3. disconnect to detach"
          else
            ">>> PROCESS STATE: RUNNING (not paused) <<<\n\n" \
            "Process resumed successfully (no breakpoints set).\n\n" \
            "Next steps:\n" \
            "1. set_breakpoint to add breakpoints\n" \
            "2. trigger_request to send an HTTP request and hit a breakpoint"
          end
          timeout_sec = server_context[:session_manager]&.timeout
          if timeout_sec
            text += "\n\nNote: The debug session will remain active for " \
                    "#{timeout_sec / 60} minutes of inactivity. Any tool call resets the timer."
          end
          text = append_http_response(text, pending)
          MCP::Tool::Response.new([{ type: "text", text: text }])
        rescue DebugMcp::ConnectionError => e
          text = if e.message.include?("Connection lost") || e.message.include?("connection closed")
            DebugMcp::ExitMessageBuilder.build_exit_message(
              "Program finished execution (connection closed).", e.final_output, client,
            )
          else
            "Error: #{e.message}"
          end
          text = append_http_response(text, pending)
          MCP::Tool::Response.new([{ type: "text", text: text }])
        rescue DebugMcp::Error => e
          MCP::Tool::Response.new([{ type: "text", text: "Error: #{e.message}" }])
        end

        private

        def call_dap(client, server_context)
          has_breakpoints = client.breakpoint_count > 0

          # HTTP request left in flight by trigger_request: interrupt the
          # wait as soon as it completes, and append its response below.
          pending = client.pending_http
          client.pending_http = nil if pending

          result = if pending
            client.continue_execution { pending[:holder][:done] }
          else
            client.continue_execution
          end
          handled = client.handle_stop_outcome(result, exit_header: "Program finished execution.")

          # When the pending request completed, re-pause (best-effort) so the
          # request's remaining Rails Events can be fetched and appended —
          # the same post-request state trigger_request leaves behind.
          repaused = false
          if handled[:type] == :interrupted && pending
            repaused = begin
              client.auto_repause!
              true
            rescue DebugMcp::Error
              false
            end
          end

          text = case handled[:type]
          when :stopped
            "Execution resumed.\n\n#{handled[:text]}"
          when :terminated
            handled[:text]
          when :interrupted
            if repaused
              "The pending HTTP request completed before any breakpoint was hit.\n" \
              "The process has been re-paused. You can set breakpoints, evaluate code, " \
              "or use 'trigger_request' again."
            else
              ">>> PROCESS STATE: RUNNING (not paused) <<<\n\n" \
              "The pending HTTP request completed before any breakpoint was hit.\n" \
              "Any investigation tool will pause the process again."
            end
          else # :timeout
            base = if has_breakpoints
              ">>> PROCESS STATE: RUNNING (not paused) <<<\n\n" \
              "No breakpoint was hit within the timeout period.\n\n" \
              "Next steps:\n" \
              "1. set_breakpoint on a specific code path\n" \
              "2. disconnect to detach"
            else
              ">>> PROCESS STATE: RUNNING (not paused) <<<\n\n" \
              "Process resumed successfully (no breakpoints set).\n\n" \
              "Next steps:\n" \
              "1. set_breakpoint to add breakpoints\n" \
              "2. any investigation tool will pause the process again"
            end
            timeout_sec = server_context[:session_manager]&.timeout
            if timeout_sec
              base += "\n\nNote: The debug session will remain active for " \
                      "#{timeout_sec / 60} minutes of inactivity. Any tool call resets the timer."
            end
            base
          end

          text = append_http_response(text, pending)
          text = append_pending_events(text, client, pending)

          # A stop before the request finished (another breakpoint
          # mid-request): keep the pending info so a later continue still
          # delivers the HTTP response and the remaining events.
          if pending && !pending[:holder][:done] && handled[:type] == :stopped
            client.pending_http = pending
          end

          MCP::Tool::Response.new([{ type: "text", text: text }])
        end

        # Append the pending request's Rails Events that happened AFTER the
        # last render (the breakpoint stop that created the pending state).
        # DAP sessions only — console pending_http has no :request_id.
        def append_pending_events(text, client, pending)
          return text unless pending && pending[:request_id]
          return text unless client.connected? && client.paused

          formatted = DebugMcp::Tools::TriggerRequest.send(
            :formatted_events_text, client, pending[:request_id],
            limits: pending[:event_limits] || DebugMcp::EventFormatter::DEFAULT_LIMITS,
            include_debug_eval: pending[:include_debug_eval] ? true : false,
            since_ts: pending[:last_event_ts].to_f,
            watermark: pending,
          )
          return text unless formatted

          "#{text}\n\n--- Rails Events (since breakpoint) ---\n#{formatted}"
        rescue StandardError
          text
        end

        # Join the pending HTTP thread and append the response to the text.
        def append_http_response(text, pending)
          return text unless pending

          thread = pending[:thread]
          holder = pending[:holder]
          method = pending[:method]
          url = pending[:url]

          thread.join(HTTP_JOIN_TIMEOUT)

          if holder[:error]
            "#{text}\n\n--- HTTP Response ---\nHTTP #{method} #{url}\nRequest error: #{holder[:error].message}"
          elsif holder[:response]
            formatted = DebugMcp::Tools::TriggerRequest.send(:format_response, holder[:response])
            "#{text}\n\n--- HTTP Response ---\nHTTP #{method} #{url}\n#{formatted}"
          elsif holder[:done]
            "#{text}\n\n--- HTTP Response ---\nHTTP #{method} #{url}\nUnexpected state: request completed without response."
          else
            elapsed_note = format_http_elapsed(pending[:started_at])
            thread_note = thread.alive? ? "still running" : "thread exited without response"
            "#{text}\n\n--- HTTP Response ---\nHTTP #{method} #{url}\n" \
              "Request still in progress (#{thread_note}#{elapsed_note})."
          end
        rescue StandardError
          text
        end

        # Format elapsed time since HTTP request started.
        def format_http_elapsed(started_at)
          return "" unless started_at

          elapsed = (Time.now - started_at).to_i
          ", started #{elapsed}s ago"
        end

        # Check if any breakpoints are currently set.
        # Returns true if breakpoints exist, false otherwise.
        def check_breakpoints(client)
          output = client.send_command("info breakpoints")
          !output.strip.empty? && !output.include?("No breakpoints")
        rescue DebugMcp::Error
          false
        end
      end
    end
  end
end
