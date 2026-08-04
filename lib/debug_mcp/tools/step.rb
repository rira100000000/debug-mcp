# frozen_string_literal: true

require "mcp"
require_relative "dap_tool_support"

module DebugMcp
  module Tools
    class Step < MCP::Tool
      description "[Control] Step into the next method call. Enters called methods to trace " \
                  "execution in detail. Use 'next' instead to stay in the current method. " \
                  "Use 'finish' to run until the current method/block returns. " \
                  "If an exception is raised and rescued during the step, it will be reported automatically."

      annotations(
        title: "Step Into",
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

      class << self
        def call(session_id: nil, server_context:)
          client = server_context[:session_manager].client(session_id)

          if DapToolSupport.dap_session?(client)
            return DapToolSupport.stop_response(
              client, client.step_in,
              exit_header: "Program exited during step.",
              running_message: DapToolSupport::RUNNING_AFTER_STEP,
            )
          end

          output = client.send_command("step")

          if output.strip.empty? && client.process_finished?
            text = DebugMcp::ExitMessageBuilder.build_exit_message(
              "Program exited during step.", output, client,
            )
            return MCP::Tool::Response.new([{ type: "text", text: text }])
          end

          client.cleanup_one_shot_breakpoints(output)
          output = DebugMcp::StopEventAnnotator.annotate_breakpoint_hit(output)
          output = DebugMcp::StopEventAnnotator.enrich_stop_context(output, client)

          MCP::Tool::Response.new([{ type: "text", text: output }])
        rescue DebugMcp::SessionError => e
          text = if e.message.include?("session ended") || e.message.include?("finished execution")
            DebugMcp::ExitMessageBuilder.build_exit_message("Program exited during step.", e.final_output, client)
          else
            "Error: #{e.message}"
          end
          MCP::Tool::Response.new([{ type: "text", text: text }])
        rescue DebugMcp::ConnectionError => e
          text = if e.message.include?("Connection lost") || e.message.include?("connection closed")
            DebugMcp::ExitMessageBuilder.build_exit_message("Program exited during step.", e.final_output, client)
          else
            "Error: #{e.message}"
          end
          MCP::Tool::Response.new([{ type: "text", text: text }])
        rescue DebugMcp::Error => e
          MCP::Tool::Response.new([{ type: "text", text: "Error: #{e.message}" }])
        end
      end
    end
  end
end
