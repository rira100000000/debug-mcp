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

    it "re-pauses after the pending request completes and appends the events delta" do
      holder = { done: true, response: { status: 200, headers: {}, body: "{}" } }
      thread = instance_double(Thread)
      allow(thread).to receive(:join)
      allow(thread).to receive(:alive?).and_return(false)
      pending = { thread: thread, holder: holder, method: "GET", url: "http://x/users",
                  started_at: Time.now, request_id: "req-9", event_limits: nil,
                  include_debug_eval: false, last_event_ts: 5.0 }
      allow(session).to receive(:pending_http).and_return(pending)
      allow(session).to receive(:continue_execution).and_return({ type: :interrupted })
      allow(session).to receive(:handle_stop_outcome).and_return({ type: :interrupted, text: nil })
      allow(session).to receive(:auto_repause!).and_return(true)
      allow(DebugMcp::NotificationsSubscriber).to receive(:fetch_by_request_id)
        .with(session, "req-9")
        .and_return([
          { name: "sql.active_record", timestamp: 4.0, duration_ms: 1.0, source: :request,
            data: { sql: "SELECT before_bp", query_name: "", binds: [], cached: false } },
          { name: "sql.active_record", timestamp: 6.0, duration_ms: 1.0, source: :request,
            data: { sql: "SELECT after_bp", query_name: "", binds: [], cached: false } },
        ])

      response = described_class.call(server_context: server_context)
      text = response_text(response)

      expect(text).to include("re-paused")
      expect(text).to include("--- Rails Events (since breakpoint) ---")
      expect(text).to include("SELECT after_bp")
      expect(text).not_to include("SELECT before_bp") # already shown at the BP stop
      expect(pending[:last_event_ts]).to eq(6.0)
    end

    it "keeps the pending info when stopping mid-request so a later continue delivers the response" do
      holder = { done: false }
      thread = instance_double(Thread)
      allow(thread).to receive(:join)
      allow(thread).to receive(:alive?).and_return(true)
      pending = { thread: thread, holder: holder, method: "GET", url: "http://x/users",
                  started_at: Time.now, request_id: "req-9", last_event_ts: 0.0 }
      allow(session).to receive(:pending_http).and_return(pending)
      allow(session).to receive(:continue_execution).and_return({ type: :stopped, body: {} })
      allow(session).to receive(:handle_stop_outcome).and_return({ type: :stopped, text: "Stop by: breakpoint" })
      allow(DebugMcp::NotificationsSubscriber).to receive(:fetch_by_request_id).and_return([])

      response = described_class.call(server_context: server_context)

      expect(response_text(response)).to include("Request still in progress")
      expect(session).to have_received(:pending_http=).with(nil)
      expect(session).to have_received(:pending_http=).with(pending)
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

  describe "default protocol" do
    it "connect uses DAP when protocol is omitted" do
      response = DebugMcp::Tools::Connect.call(path: "/tmp/x.sock", server_context: server_context)

      expect(manager).to have_received(:connect).with(hash_including(protocol: :dap))
      expect(response_text(response)).to include("protocol: DAP")
    end

    it "connect uses the legacy console protocol only when asked" do
      allow(manager).to receive(:client).and_raise(DebugMcp::SessionError, "none")

      DebugMcp::Tools::Connect.call(path: "/tmp/x.sock", protocol: "console", server_context: server_context)

      expect(manager).to have_received(:connect).with(hash_excluding(protocol: :dap))
    end
  end

  describe DebugMcp::Tools::Disconnect do
    it "disconnects and reports the debug gem's cleanup" do
      response = described_class.call(server_context: server_context)

      expect(manager).to have_received(:disconnect)
      expect(response_text(response)).to include("Breakpoints were cleared and the process was resumed")
    end
  end

  describe DebugMcp::Tools::InspectObject do
    it "inspects via eval_code and structured meta queries" do
      allow(session).to receive(:eval_code).with("user")
        .and_return({ value: '#<User id: 1>', stdout: nil, error: nil })
      allow(session).to receive(:eval_string)
        .and_return('["User", [:@id, :@name], nil]')

      response = described_class.call(expression: "user", server_context: server_context)

      expect(response_text(response)).to include("Value:\n#<User id: 1>")
      expect(response_text(response)).to include("Class: User")
      expect(response_text(response)).to include("Instance variables: [:@id, :@name]")
    end

    it "reports evaluation errors" do
      allow(session).to receive(:eval_code)
        .and_return({ value: "nil", stdout: nil, error: "NameError: undefined local variable" })

      response = described_class.call(expression: "nope", server_context: server_context)

      expect(response_text(response)).to include("Error: NameError")
    end
  end

  describe DebugMcp::Tools::GetSource do
    it "resolves method sources via eval_expression probes" do
      dir = Dir.mktmpdir("dap-branch")
      file = File.join(dir, "user.rb")
      File.write(file, "class User\n  def save\n    true\n  end\nend\n")

      allow(session).to receive(:eval_string).with(/source_location\[0\]/).and_return(file)
      allow(session).to receive(:eval_expression) do |expr|
        case expr
        when /source_location\[1\]/ then "2"
        when /\.parameters\z/ then "[]"
        else "[[\"#{file}\", 2], []]"
        end
      end

      response = described_class.call(target: "User#save", server_context: server_context)

      expect(response_text(response)).to include("File: #{file}:2")
      expect(response_text(response)).to include("def save")
    ensure
      FileUtils.remove_entry(dir) if dir
    end

    it "surfaces missing targets as errors" do
      allow(session).to receive(:eval_expression)
        .and_return("#<NameError: uninitialized constant Nope>")

      response = described_class.call(target: "Nope#x", server_context: server_context)

      expect(response_text(response)).to include("Error: Nope#x: #<NameError")
    end
  end

  describe DebugMcp::Tools::TriggerRequest do
    it "reports a breakpoint hit and stores the pending HTTP request" do
      allow(session).to receive(:eval_expression).and_return("nil") # rails? probe → not Rails
      allow(session).to receive(:continue_execution)
        .and_return({ type: :stopped, body: { "reason" => "breakpoint" } })
      allow(session).to receive(:handle_stop_outcome)
        .and_return({ type: :stopped, text: "Stop by: breakpoint\n=> index at /app.rb:5" })

      response = described_class.call(method: "GET", url: "http://127.0.0.1:1/unreachable",
                                      timeout: 1, server_context: server_context)

      expect(session).to have_received(:pending_http=).with(hash_including(:thread, :holder, method: "GET"))
      expect(response_text(response)).to include("request sent")
      expect(response_text(response)).to include("Stop by: breakpoint")
    end

    it "returns the HTTP outcome when no breakpoint is hit" do
      allow(session).to receive(:eval_expression).and_return("nil")
      allow(session).to receive(:continue_execution).and_return({ type: :interrupted })

      response = described_class.call(method: "GET", url: "http://127.0.0.1:1/unreachable",
                                      timeout: 1, server_context: server_context)

      # Connection refused → request error path, no breakpoint
      expect(response_text(response)).to include("Request error")
    end
  end

  describe "trap-context escape via temporary dispatch breakpoint" do
    it "defers setup, escapes at the dispatch stop, then continues to the user's breakpoint" do
      allow(session).to receive(:eval_expression).with("defined?(Rails)").and_return('"constant"')
      allow(session).to receive(:in_trap_context?).and_return(true, false)
      allow(session).to receive(:run_debug_command) do |cmd|
        case cmd
        when /\Abreak ActionController::Metal#dispatch\z/
          "#5  BP - Method  ActionController::Metal#dispatch"
        when "info breakpoints"
          "#5  BP - Method  ActionController::Metal#dispatch"
        else
          ""
        end
      end

      dap_client = instance_double(DebugMcp::DapClient)
      allow(session).to receive(:client).and_return(dap_client)
      # First stop: the dispatch escape; after the second continue: user bp
      allow(dap_client).to receive(:stack_trace).and_return(
        [{ "name" => "ActionController::Metal#dispatch",
           "source" => { "path" => "/gems/action_controller/metal.rb" }, "line" => 10 }],
        [{ "name" => "UsersController#index",
           "source" => { "path" => "/app/users_controller.rb" }, "line" => 6 }],
      )

      allow(session).to receive(:eval_expression).with(/debug_mcp_subscriber_ok/, timeout: 15)
        .and_return(":debug_mcp_subscriber_ok")
      allow(session).to receive(:continue_execution).and_return(
        { type: :stopped, body: { "reason" => "breakpoint" } },
        { type: :stopped, body: { "reason" => "breakpoint" } },
      )
      allow(session).to receive(:handle_stop_outcome)
        .and_return({ type: :stopped, text: "Stop by: breakpoint at users_controller.rb:6" })
      allow(session).to receive(:eval_string).and_return("[]")

      response = DebugMcp::Tools::TriggerRequest.call(
        method: "GET", url: "http://127.0.0.1:1/unreachable", timeout: 1,
        server_context: server_context,
      )

      expect(session).to have_received(:run_debug_command).with("break ActionController::Metal#dispatch")
      expect(session).to have_received(:run_debug_command).with("delete 5")
      expect(session).to have_received(:continue_execution).twice
      expect(response_text(response)).to include("Breakpoint hit")
    end

    it "does not arm the escape in normal context" do
      allow(session).to receive(:eval_expression).with("defined?(Rails)").and_return('"constant"')
      allow(session).to receive(:in_trap_context?).and_return(false)
      allow(session).to receive(:eval_expression).with(/debug_mcp_subscriber_ok/, timeout: 15)
        .and_return(":debug_mcp_subscriber_ok")
      allow(session).to receive(:eval_string).and_return(nil)
      allow(session).to receive(:continue_execution).and_return({ type: :interrupted })

      DebugMcp::Tools::TriggerRequest.call(
        method: "GET", url: "http://127.0.0.1:1/unreachable", timeout: 1,
        server_context: server_context,
      )

      expect(session).not_to have_received(:run_debug_command) if session.respond_to?(:run_debug_command)
    end
  end

  describe "breakpoint spec bookkeeping on DAP sessions" do
    it "records specs for line/catch breakpoints and skips one-shots" do
      allow(session).to receive(:set_line_breakpoint).and_return({ text: "#1  BP - Line  /app.rb:10" })
      allow(session).to receive(:set_catch_breakpoint).and_return({ text: '#2  BP - Catch  "MyError"' })

      DebugMcp::Tools::SetBreakpoint.call(file: "/app.rb", line: 10, server_context: server_context)
      DebugMcp::Tools::SetBreakpoint.call(exception_class: "MyError", server_context: server_context)
      DebugMcp::Tools::SetBreakpoint.call(file: "/app.rb", line: 20, one_shot: true, server_context: server_context)

      expect(manager).to have_received(:record_breakpoint).with("break /app.rb:10")
      expect(manager).to have_received(:record_breakpoint).with("catch MyError")
      expect(manager).not_to have_received(:record_breakpoint).with("break /app.rb:20")
    end

    it "removes matching specs when breakpoints are removed" do
      allow(session).to receive(:remove_breakpoints_by).and_return({ text: "Deleted breakpoint #2" })

      DebugMcp::Tools::RemoveBreakpoint.call(exception_class: "MyError", server_context: server_context)

      expect(manager).to have_received(:remove_breakpoint_specs_matching).with("catch MyError")
    end
  end

  describe DebugMcp::NotificationsSubscriber do
    it "defers installation in signal trap context (Zeitwerk const_added would raise)" do
      allow(session).to receive(:eval_expression).with("defined?(Rails)").and_return('"constant"')
      allow(session).to receive(:in_trap_context?).and_return(true)

      expect(described_class.install(session)).to be false
    end

    it "installs via a plain evaluate in normal context" do
      allow(session).to receive(:eval_expression).with("defined?(Rails)").and_return('"constant"')
      allow(session).to receive(:in_trap_context?).and_return(false)
      allow(session).to receive(:eval_expression).with(/debug_mcp_subscriber_ok/, timeout: 15)
        .and_return(":debug_mcp_subscriber_ok")

      expect(described_class.install(session)).to be true
    end

    it "fetches events as exact JSON through eval_string" do
      # The fetch reads @buffer lock-free (trap-context safe) and filters
      # by request_id inline — see notifications_subscriber_spec.
      allow(session).to receive(:eval_string)
        .with(/instance_variable_get\(:@buffer\).*"req-1"/)
        .and_return('[{"name":"sql.active_record","request_id":"req-1"}]')

      events = described_class.fetch_by_request_id(session, "req-1")

      expect(events).to eq([{ name: "sql.active_record", request_id: "req-1" }])
    end
  end

  describe "rails tools on DAP sessions" do
    it "rails_info runs through the protocol-aware RailsHelper" do
      allow(session).to receive(:eval_expression).with("defined?(Rails)").and_return('"constant"')
      allow(session).to receive(:eval_string) do |expr, *|
        expr.include?("Rails.version") ? "7.1.0" : nil
      end

      response = DebugMcp::Tools::RailsInfo.call(server_context: server_context)

      expect(response_text(response)).not_to include("not yet supported")
      expect(response_text(response)).not_to include("Not a Rails application")
    end

    it "rails_info reports non-Rails processes" do
      allow(session).to receive(:eval_expression).and_return("nil")

      response = DebugMcp::Tools::RailsInfo.call(server_context: server_context)

      expect(response_text(response)).to include("Not a Rails application")
    end
  end
end
