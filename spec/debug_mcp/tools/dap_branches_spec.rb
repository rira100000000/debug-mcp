# frozen_string_literal: true

# Unit coverage for the DAP branches of the migrated tools, using a mocked
# DapSession. The console branches keep their existing per-tool specs.
RSpec.describe "DAP tool branches" do
  let(:session) { build_mock_dap_session }
  let(:manager) { build_mock_manager(client: session) }
  let(:server_context) { { session_manager: manager } }

  describe DebugMcp::Tools::Next do
    it "steps over and renders the stop outcome" do
      allow(session).to receive(:step_over).and_return({ type: :stopped, body: { "reason" => "step" } })
      allow(session).to receive(:handle_stop_outcome)
        .and_return({ type: :stopped, text: "Stop by: step\n=> foo at /a.rb:2" })

      response = described_class.call(server_context: server_context)

      expect(response_text(response)).to include("Stop by: step")
    end

    it "reports the running state on timeout" do
      allow(session).to receive(:step_over).and_return({ type: :timeout })
      allow(session).to receive(:handle_stop_outcome).and_return({ type: :timeout, text: nil })

      response = described_class.call(server_context: server_context)

      expect(response_text(response)).to include("RUNNING (not paused)")
    end
  end

  describe DebugMcp::Tools::Step do
    it "steps in via the DAP session" do
      expect(session).to receive(:step_in).and_return({ type: :stopped, body: {} })
      allow(session).to receive(:handle_stop_outcome).and_return({ type: :stopped, text: "stopped" })

      response = described_class.call(server_context: server_context)

      expect(response_text(response)).to eq("stopped")
    end
  end

  describe DebugMcp::Tools::Finish do
    it "steps out and labels the caller frame" do
      allow(session).to receive(:step_out).and_return({ type: :stopped, body: {} })
      allow(session).to receive(:handle_stop_outcome).and_return({ type: :stopped, text: "at caller" })

      response = described_class.call(server_context: server_context)

      expect(response_text(response)).to include("Method/block returned")
      expect(response_text(response)).to include("at caller")
    end
  end

  describe DebugMcp::Tools::ContinueExecution do
    it "renders a breakpoint stop" do
      allow(session).to receive(:continue_execution).and_return({ type: :stopped, body: {} })
      allow(session).to receive(:handle_stop_outcome).and_return({ type: :stopped, text: "Stop by: breakpoint" })

      response = described_class.call(server_context: server_context)

      expect(response_text(response)).to include("Execution resumed.")
      expect(response_text(response)).to include("Stop by: breakpoint")
    end

    it "renders the exit message when the program finishes" do
      allow(session).to receive(:continue_execution).and_return({ type: :terminated, exit_code: 0 })
      allow(session).to receive(:handle_stop_outcome)
        .and_return({ type: :terminated, text: "Program finished execution.\nExit status: 0 (success)" })

      response = described_class.call(server_context: server_context)

      expect(response_text(response)).to include("Program finished execution.")
    end

    it "explains the running state on timeout" do
      allow(session).to receive(:continue_execution).and_return({ type: :timeout })
      allow(session).to receive(:handle_stop_outcome).and_return({ type: :timeout, text: nil })

      response = described_class.call(server_context: server_context)

      expect(response_text(response)).to include("RUNNING (not paused)")
    end
  end

  describe DebugMcp::Tools::EvaluateCode do
    it "returns the value" do
      allow(session).to receive(:eval_code).with("1 + 2").and_return({ value: "3", stdout: nil, error: nil })

      response = described_class.call(code: "1 + 2", server_context: server_context)

      expect(response_text(response)).to eq("3")
    end

    it "shows captured stdout when it differs from the value" do
      allow(session).to receive(:eval_code)
        .and_return({ value: "nil", stdout: "hello\n", error: nil })

      response = described_class.call(code: "puts 'hello'", server_context: server_context)

      expect(response_text(response)).to include("Return value:\nnil")
      expect(response_text(response)).to include("Captured stdout:\nhello")
    end

    it "reports evaluation errors" do
      allow(session).to receive(:eval_code)
        .and_return({ value: "nil", stdout: nil, error: "NoMethodError: undefined method 'x'" })

      response = described_class.call(code: "x.y", server_context: server_context)

      expect(response_text(response)).to include("Error: NoMethodError")
    end

    it "still prepends safety warnings" do
      allow(session).to receive(:eval_code)
        .and_return({ value: "1", stdout: nil, error: nil })

      response = described_class.call(code: "File.write('/tmp/x', 'y'); 1", server_context: server_context)

      expect(response_text(response)).to include("WARNING")
    end
  end

  describe DebugMcp::Tools::SetBreakpoint do
    it "routes exception breakpoints to the catch registry" do
      expect(session).to receive(:set_catch_breakpoint).with("MyError")
        .and_return({ text: '#1  BP - Catch  "MyError" (subclasses included)' })

      response = described_class.call(exception_class: "MyError", server_context: server_context)

      expect(response_text(response)).to include("BP - Catch")
    end

    it "routes line breakpoints with options" do
      expect(session).to receive(:set_line_breakpoint)
        .with("/app.rb", 10, condition: "x > 1", one_shot: true)
        .and_return({ text: "#1  BP - Line  /app.rb:10" })

      response = described_class.call(file: "/app.rb", line: 10, condition: "x > 1",
                                      one_shot: true, server_context: server_context)

      expect(response_text(response)).to include("BP - Line")
    end

    it "appends condition syntax warnings" do
      allow(session).to receive(:set_line_breakpoint).and_return({ text: "#1  BP - Line  /app.rb:10" })
      allow(session).to receive(:validate_condition_syntax).and_return("WARNING: Condition may have a syntax error")

      response = described_class.call(file: "/app.rb", line: 10, condition: "x >",
                                      server_context: server_context)

      expect(response_text(response)).to include("WARNING: Condition")
    end
  end

  describe DebugMcp::Tools::RemoveBreakpoint do
    it "removes all breakpoints" do
      expect(session).to receive(:remove_all_breakpoints).and_return({ text: "Deleted all 2 breakpoint(s)." })

      response = described_class.call(all: true, server_context: server_context)

      expect(response_text(response)).to include("Deleted all 2")
    end

    it "removes by exception class" do
      expect(session).to receive(:remove_breakpoints_by)
        .with(file: nil, line: nil, method: nil, exception_class: "MyError")
        .and_return({ text: "Deleted breakpoint #2" })

      response = described_class.call(exception_class: "MyError", server_context: server_context)

      expect(response_text(response)).to include("Deleted breakpoint #2")
    end
  end

  describe DebugMcp::Tools::GetContext do
    it "returns the session's rendered context" do
      allow(session).to receive(:context_text).and_return("=== Current Location ===\nfoo")

      response = described_class.call(server_context: server_context)

      expect(response_text(response)).to include("=== Current Location ===")
    end
  end

  describe DebugMcp::Tools::RunDebugCommand do
    it "runs console commands through the passthrough" do
      expect(session).to receive(:run_debug_command).with("info breakpoints").and_return("#0 BP - Line ...")

      response = described_class.call(command: "info breakpoints", server_context: server_context)

      expect(response_text(response)).to include("#0 BP - Line")
    end

    it "rejects resuming commands" do
      response = described_class.call(command: "c", server_context: server_context)

      expect(response_text(response)).to include("use the dedicated tools")
    end
  end

  describe DebugMcp::Tools::Disconnect do
    it "disconnects and reports the debug gem's cleanup" do
      response = described_class.call(server_context: server_context)

      expect(manager).to have_received(:disconnect)
      expect(response_text(response)).to include("Breakpoints were cleared and the process was resumed")
    end
  end

  describe "tools without a DAP implementation yet" do
    {
      DebugMcp::Tools::InspectObject => { expression: "user" },
      DebugMcp::Tools::GetSource => { target: "User#save" },
      DebugMcp::Tools::RailsInfo => {},
      DebugMcp::Tools::RailsRoutes => {},
      DebugMcp::Tools::RailsModel => {},
    }.each do |tool, params|
      it "#{tool.name_value} explains the limitation" do
        response = tool.call(**params, server_context: server_context)

        expect(response_text(response)).to include("not yet supported on DAP")
      end
    end

    it "trigger_request explains the limitation" do
      response = DebugMcp::Tools::TriggerRequest.call(
        method: "GET", url: "http://localhost:3000/", server_context: server_context,
      )

      expect(response_text(response)).to include("not yet supported on DAP")
    end
  end
end
