# frozen_string_literal: true

require "mcp"
require_relative "dap_tool_support"

module DebugMcp
  module Tools
    class RunDebugCommand < MCP::Tool
      description "[Control] Execute a raw debugger command for advanced operations not covered " \
                  "by other tools. Examples: 'up'/'down' (move stack frames), " \
                  "'info threads', 'watch @name'. " \
                  "Note: For catching exceptions, prefer set_breakpoint(exception_class: 'NoMethodError') instead."

      annotations(
        title: "Run Debug Command",
        read_only_hint: false,
        destructive_hint: false,
        open_world_hint: false,
      )

      input_schema(
        properties: {
          command: {
            type: "string",
            description: "Debugger command to execute (e.g., 'finish', 'up', 'down', " \
                         "'frame 3', 'info threads', 'watch @name', 'catch NoMethodError')",
          },
          session_id: {
            type: "string",
            description: "Debug session ID (uses default session if omitted)",
          },
        },
        required: ["command"],
      )

      class << self
        # Commands that resume execution. On DAP sessions these must go
        # through the dedicated tools so the session's stop-state tracking
        # stays consistent.
        DAP_RESUME_COMMANDS = /\A(c|continue|n|next|s|step|fin|finish)\b/

        def call(command:, session_id: nil, server_context:)
          manager = server_context[:session_manager]
          client = manager.client(session_id)

          if DapToolSupport.dap_session?(client)
            if command.strip.match?(DAP_RESUME_COMMANDS)
              return MCP::Tool::Response.new([{ type: "text", text:
                "Error: '#{command.strip}' resumes execution. On DAP sessions use the dedicated tools " \
                "(continue_execution, next, step, finish) so the session state stays consistent." }])
            end
            begin
              output = client.run_debug_command(command)
              output = "(no output)" if output.strip.empty?
              return MCP::Tool::Response.new([{ type: "text", text: output }])
            rescue DebugMcp::Error => e
              return MCP::Tool::Response.new([{ type: "text", text: "Error: #{e.message}" }])
            end
          end

          client.auto_repause!

          output = client.send_command(command)

          # Track catch breakpoints for preservation across sessions
          if command.strip =~ /\Acatch\s+(\S+)/
            manager.record_breakpoint(command.strip)
          end

          MCP::Tool::Response.new([{ type: "text", text: output }])
        rescue DebugMcp::Error => e
          MCP::Tool::Response.new([{ type: "text", text: "Error: #{e.message}" }])
        end
      end
    end
  end
end
