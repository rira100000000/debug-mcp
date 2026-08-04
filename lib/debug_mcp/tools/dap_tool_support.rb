# frozen_string_literal: true

require "mcp"

module DebugMcp
  module Tools
    # Shared helpers for the DAP branches of the MCP tools.
    #
    # During the console→DAP migration each tool keeps its console path
    # byte-identical and adds a DAP path guarded by `client.dap?`; these
    # helpers keep those branches thin. The console paths (and this module)
    # disappear when the migration completes.
    module DapToolSupport
      module_function

      def dap_session?(client)
        client.respond_to?(:dap?) && client.dap?
      end

      # Response for tools that have no DAP implementation yet.
      def unsupported(tool_name, alternative: nil)
        text = "Error: '#{tool_name}' is not yet supported on DAP protocol sessions."
        text += "\n#{alternative}" if alternative
        text += "\nTo use this tool, reconnect without protocol: \"dap\" (console protocol)."
        MCP::Tool::Response.new([{ type: "text", text: text }])
      end

      # Turn a resume outcome (from DapSession#continue_execution / step_*)
      # into a tool response.
      def stop_response(client, result, exit_header:, running_message:)
        handled = client.handle_stop_outcome(result, exit_header: exit_header)
        text = handled[:type] == :timeout ? running_message : handled[:text]
        MCP::Tool::Response.new([{ type: "text", text: text }])
      end

      RUNNING_AFTER_STEP = ">>> PROCESS STATE: RUNNING (not paused) <<<\n\n" \
                           "The step did not complete within the timeout. " \
                           "The current line may be executing something slow or blocking.\n" \
                           "Any investigation tool will try to pause the process again."
    end
  end
end
