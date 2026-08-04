# frozen_string_literal: true

require_relative "../support/fake_dap_server"

RSpec.describe DebugMcp::DapSession do
  after do
    @session&.client&.hard_close
    @server&.close
  end

  DEFAULT_FRAME = { id: 11, name: "<main>", line: 3, source: { path: "/tmp/dap-session-spec.rb" } }.freeze

  # Scripted server covering the requests DapSession issues.
  #
  # evaluate_map maps expression patterns to results (or procs). Top-level
  # evaluates return the mapped value as the display result; eval_string
  # staging requests (`$__debug_mcp_str = [(inner)]...`) match the map
  # against the INNER expression and serve the mapped value as the exact
  # string through the base64 slice protocol. on_request runs first and
  # wins by returning true.
  def start_session(evaluate_map: {}, frame: DEFAULT_FRAME, on_request: nil, pause: true)
    staged = { b64: nil }
    @server = FakeDapServer.new do |srv, req|
      handled = on_request&.call(srv, req)
      next true if handled

      case req["command"]
      when "configurationDone"
        srv.send_response(req)
        srv.send_event("stopped", { reason: "pause", threadId: 1, allThreadsStopped: true })
        true
      when "stackTrace"
        srv.send_response(req, body: { stackFrames: [frame] })
        true
      when "scopes"
        srv.send_response(req, body: { scopes: [{ name: "Local variables", variablesReference: 100 }] })
        true
      when "variables"
        ref = req.dig("arguments", "variablesReference")
        vars = if ref == 100
          [
            { name: "a", value: "1", type: "Integer", variablesReference: 0 },
            { name: "%self", value: "main", type: "Object", variablesReference: 200 },
          ]
        else
          [{ name: "@greeting", value: '"hi"', type: "String", variablesReference: 0 }]
        end
        srv.send_response(req, body: { variables: vars })
        true
      when "setBreakpoints"
        bps = req.dig("arguments", "breakpoints") || []
        srv.send_response(req, body: { breakpoints: bps.map { { verified: true } } })
        true
      when "setExceptionBreakpoints"
        opts = req.dig("arguments", "exceptionOptions") || []
        filters = req.dig("arguments", "filters") || []
        srv.send_response(req, body: { breakpoints: (filters + opts).map { { verified: true } } })
        true
      when "evaluate"
        expr = req.dig("arguments", "expression")
        case expr
        when /\A\$__debug_mcp_str = \[\((.*)\)\]\.map/m
          # eval_string staging: resolve the inner expression via the map
          # and stage its base64 form, answering with the byte size.
          inner = ::Regexp.last_match(1)
          entry = evaluate_map.find { |pattern, _| pattern === inner }
          raw = entry && entry[1]
          raw = raw.call(inner) if raw.respond_to?(:call)
          if raw.nil?
            staged[:b64] = nil
            srv.send_response(req, body: { result: "nil", variablesReference: 0 })
          else
            staged[:b64] = [raw.to_s].pack("m0")
            srv.send_response(req, body: { result: staged[:b64].bytesize.to_s, variablesReference: 0 })
          end
        when /\A\$__debug_mcp_str\[(\d+), (\d+)\]\z/
          slice = staged[:b64].to_s[::Regexp.last_match(1).to_i, ::Regexp.last_match(2).to_i]
          srv.send_response(req, body: { result: "\"#{slice}\"", variablesReference: 0 })
        when "$__debug_mcp_str = nil"
          srv.send_response(req, body: { result: "nil", variablesReference: 0 })
        when /\$__debug_mcp_cap = StringIO\.new.*:redirected/m
          srv.send_response(req, body: { result: ":redirected", variablesReference: 0 })
        else
          entry = evaluate_map.find { |pattern, _| pattern === expr }
          result = entry ? entry[1] : "nil"
          result = result.call(expr) if result.respond_to?(:call)
          srv.send_response(req, body: { result: result, variablesReference: 0 })
        end
        true
      else
        false
      end
    end

    @session = DebugMcp::DapSession.connect(path: @server.path, pause: pause)
  end

  describe ".connect" do
    it "detects the target PID via evaluate" do
      session = start_session(evaluate_map: { /Process\.pid/ => "4242" })

      expect(session.pid).to eq(4242)
      expect(session.paused).to be true
      expect(session.dap?).to be true
    end

    it "renders an initial stop report with a source snippet" do
      file = File.join(Dir.mktmpdir("dap-session"), "t.rb")
      File.write(file, "a = 1\nb = 2\nc = a + b\nputs c\n")
      frame = { id: 1, name: "<main>", line: 3, source: { path: file } }

      session = start_session(frame: frame)
      report = session.initial_stop_report

      expect(report).to include("process paused")
      expect(report).to include("<main> at #{file}:3")
      expect(report).to include("=> 3| c = a + b")
    end
  end

  describe "#eval_code" do
    it "returns the value and captured stdout" do
      session = start_session(evaluate_map: {
        /\A\$__debug_mcp_val\.inspect\z/ => "6",
        /\$__debug_mcp_cap\.string/ => "out!\n",
      })

      result = session.eval_code("puts 'out!'; 2 * 3")

      expect(result[:value]).to eq("6")
      expect(result[:stdout]).to eq("out!\n")
      expect(result[:error]).to be_nil
    end

    it "fetches long multi-line values exactly (past the 180-char DAP preview cap)" do
      long_value = Array.new(30) { |i| "line #{i} of a value well past the preview cap" }.join("\n")
      session = start_session(evaluate_map: {
        /\A\$__debug_mcp_val\.inspect\z/ => long_value,
      })

      result = session.eval_code("something_long")

      expect(result[:value]).to eq(long_value)
    end

    it "reports errors raised by the code" do
      session = start_session(evaluate_map: {
        /\A\$__debug_mcp_err\.tap/ => "RuntimeError: kaboom",
      })

      result = session.eval_code("raise 'kaboom'")

      expect(result[:error]).to eq("RuntimeError: kaboom")
    end

    it "suspends catch breakpoints during evaluation and restores them" do
      session = start_session
      session.set_catch_breakpoint("MyError")

      session.eval_code("1 + 1")

      requests = @server.requests("setExceptionBreakpoints")
      # 1: initial set, 2: suspend (empty), 3: restore
      expect(requests.size).to eq(3)
      expect(requests[1].dig("arguments", "exceptionOptions")).to eq([])
      expect(requests[2].dig("arguments", "exceptionOptions").first.dig("path", 0, "names")).to eq(["MyError"])
    end

    it "wraps events with SourceTagging so debug evals are distinguishable" do
      seen = nil
      session = start_session(evaluate_map: {
        /\A\$__debug_mcp_err = nil; \$__debug_mcp_val = begin;/ => ->(expr) {
          seen = expr
          "nil"
        },
      })

      session.eval_code("1")

      expect(seen).to include("_debug_mcp_event_source")
    end
  end

  describe "breakpoint registry" do
    it "assigns its own numbers and re-sends the full per-file set" do
      session = start_session

      r1 = session.set_line_breakpoint("/tmp/app.rb", 10)
      r2 = session.set_line_breakpoint("/tmp/app.rb", 20, condition: "x > 1")

      expect(r1[:text]).to include("#1  BP - Line  /tmp/app.rb:10")
      expect(r2[:text]).to include("#2  BP - Line  /tmp/app.rb:20")

      last = @server.requests("setBreakpoints").last["arguments"]
      expect(last["breakpoints"]).to eq([
        { "line" => 10 },
        { "line" => 20, "condition" => "x > 1" },
      ])
    end

    it "detects duplicate line breakpoints" do
      session = start_session
      session.set_line_breakpoint("/tmp/app.rb", 10)

      result = session.set_line_breakpoint("/tmp/app.rb", 10)

      expect(result[:text]).to include("Already set")
      expect(session.breakpoint_count).to eq(1)
    end

    it "sets catch breakpoints via exceptionOptions" do
      session = start_session

      result = session.set_catch_breakpoint("ActiveRecord::RecordNotFound")

      expect(result[:text]).to include('BP - Catch  "ActiveRecord::RecordNotFound"')
      args = @server.requests("setExceptionBreakpoints").last["arguments"]
      expect(args["exceptionOptions"]).to eq([
        { "path" => [{ "names" => ["ActiveRecord::RecordNotFound"] }], "breakMode" => "always" },
      ])
    end

    it "sets method breakpoints through the ,break passthrough" do
      session = start_session(on_request: lambda { |srv, req|
        expr = req.dig("arguments", "expression")
        next false unless req["command"] == "evaluate" && expr&.start_with?(",")

        srv.send_response(req, body: { result: "(rdbg:command) #{expr[1..]}", variablesReference: 0 })
        srv.send_event("output", { category: "console", output: "#0  BP - Method  User#save at /app/user.rb:5\n" })
        true
      })

      result = session.set_method_breakpoint("User#save")

      expect(result[:text]).to include("BP - Method  User#save")
      expect(@server.requests("evaluate").map { |r| r.dig("arguments", "expression") })
        .to include(",break User#save")
    end

    it "registers a deferred method breakpoint whose output arrives late (pending class)" do
      # `,break` output is asynchronous: here the break command itself yields
      # nothing, and the pending entry shows up only in the second
      # `info breakpoints` poll — the shape of the original orphan-BP bug.
      info_calls = 0
      session = start_session(on_request: lambda { |srv, req|
        expr = req.dig("arguments", "expression")
        next false unless req["command"] == "evaluate" && expr&.start_with?(",")

        srv.send_response(req, body: { result: "(rdbg:command) #{expr[1..]}", variablesReference: 0 })
        if expr == ",info breakpoints"
          info_calls += 1
          if info_calls >= 2
            srv.send_event("output", { category: "console",
                                       output: "Unknown constant name: \"Later\"\n#0  BP - Method (pending)  Later#run\n" })
          end
        end
        true
      })

      result = session.set_method_breakpoint("Later#run")

      expect(result[:text]).to include("#1  BP - Method  Later#run")
      expect(result[:text]).to include("pending")
      expect(result[:error]).to be_nil
      expect(session.breakpoint_count).to eq(1)
      expect(session.breakpoints_text).to include("[pending")
    end

    it "removes a pending method breakpoint by method name" do
      deleted = nil
      session = start_session(on_request: lambda { |srv, req|
        expr = req.dig("arguments", "expression")
        next false unless req["command"] == "evaluate" && expr&.start_with?(",")

        srv.send_response(req, body: { result: "(rdbg:command) #{expr[1..]}", variablesReference: 0 })
        case expr
        when ",info breakpoints", ",break Later#run"
          srv.send_event("output", { category: "console",
                                     output: "#3  BP - Method (pending)  Later#run\n" })
        when /\A,delete (\d+)\z/
          deleted = ::Regexp.last_match(1)
        end
        true
      })

      session.set_method_breakpoint("Later#run")
      result = session.remove_breakpoints_by(method: "Later#run")

      expect(result[:text]).to include("Deleted breakpoint #1")
      expect(deleted).to eq("3")
      expect(session.breakpoint_count).to eq(0)
    end

    it "reports an error when the method breakpoint never appears in the listing" do
      stub_const("DebugMcp::DapSession::METHOD_BP_VERIFY_TIMEOUT", 0.4)
      session = start_session(on_request: lambda { |srv, req|
        expr = req.dig("arguments", "expression")
        next false unless req["command"] == "evaluate" && expr&.start_with?(",")

        srv.send_response(req, body: { result: "(rdbg:command) #{expr[1..]}", variablesReference: 0 })
        if expr.start_with?(",break")
          srv.send_event("output", { category: "console", output: "Not a constant name: \"lowercase\"\n" })
        end
        true
      })

      result = session.set_method_breakpoint("lowercase#nope")

      expect(result[:error]).to be true
      expect(result[:text]).to include("Could not set method breakpoint")
      expect(result[:text]).to include("Not a constant name")
      expect(session.breakpoint_count).to eq(0)
    end

    it "does not match a method breakpoint whose spec is a prefix of another" do
      stub_const("DebugMcp::DapSession::METHOD_BP_VERIFY_TIMEOUT", 0.4)
      session = start_session(on_request: lambda { |srv, req|
        expr = req.dig("arguments", "expression")
        next false unless req["command"] == "evaluate" && expr&.start_with?(",")

        srv.send_response(req, body: { result: "(rdbg:command) #{expr[1..]}", variablesReference: 0 })
        if expr == ",info breakpoints"
          srv.send_event("output", { category: "console",
                                     output: "#0  BP - Method  Foo#bar_baz at /app/foo.rb:9\n" })
        end
        true
      })

      result = session.set_method_breakpoint("Foo#bar")

      expect(result[:error]).to be true
      expect(session.breakpoint_count).to eq(0)
    end

    it "degrades gracefully when a second thread stops while already stopped" do
      sent = false
      session = start_session(on_request: lambda { |srv, req|
        next false unless req["command"] == "evaluate" &&
                          req.dig("arguments", "expression") == "trigger" && !sent

        sent = true
        srv.send_event("stopped", { reason: "breakpoint", threadId: 4, allThreadsStopped: true })
        srv.send_response(req, body: { result: "ok", variablesReference: 0 })
        true
      })
      client = session.client

      # The degrading stopped event arrives mid-request, so even the
      # in-flight evaluate aborts immediately instead of timing out.
      expect { client.evaluate("trigger") }
        .to raise_error(DebugMcp::SessionError, /stopped simultaneously/)

      expect(client.degraded?).to be true
      expect { client.evaluate("1 + 1") }
        .to raise_error(DebugMcp::SessionError, /stopped simultaneously/)
      expect { client.stack_trace }
        .to raise_error(DebugMcp::SessionError, /stopped simultaneously/)

      context = session.context_text
      expect(context).to include("WARNING")
      expect(context).to include("stopped simultaneously")
      expect(context).to include("=== Breakpoints ===")

      report = session.stop_report({ "reason" => "breakpoint" })
      expect(report).to include("WARNING")
      expect(report).to include("one_shot")

      expect { session.run_debug_command("info threads") }.not_to raise_error
    end

    it "treats same-thread duplicate stopped events as attach races, not degradation" do
      sent = false
      session = start_session(on_request: lambda { |srv, req|
        next false unless req["command"] == "evaluate" &&
                          req.dig("arguments", "expression") == "trigger" && !sent

        sent = true
        srv.send_event("stopped", { reason: "pause", threadId: 1, allThreadsStopped: true })
        srv.send_response(req, body: { result: "ok", variablesReference: 0 })
        true
      })
      client = session.client

      client.evaluate("trigger")

      expect(client.degraded?).to be false
    end

    it "detects duplicate method breakpoints in its own registry" do
      session = start_session(on_request: lambda { |srv, req|
        expr = req.dig("arguments", "expression")
        next false unless req["command"] == "evaluate" && expr&.start_with?(",")

        srv.send_response(req, body: { result: "(rdbg:command) #{expr[1..]}", variablesReference: 0 })
        srv.send_event("output", { category: "console",
                                   output: "#0  BP - Method  User#save at /app/user.rb:5\n" })
        true
      })

      session.set_method_breakpoint("User#save")
      result = session.set_method_breakpoint("User#save")

      expect(result[:text]).to include("Already set")
      expect(session.breakpoint_count).to eq(1)
    end

    it "removes a line breakpoint and re-syncs the file's set" do
      session = start_session
      session.set_line_breakpoint("/tmp/app.rb", 10)
      session.set_line_breakpoint("/tmp/app.rb", 20)

      result = session.remove_breakpoint(1)

      expect(result[:text]).to include("Deleted breakpoint #1")
      last = @server.requests("setBreakpoints").last["arguments"]
      expect(last["breakpoints"]).to eq([{ "line" => 20 }])
      expect(session.breakpoints_text).to include("#2")
      expect(session.breakpoints_text).not_to include("#1")
    end

    it "removes breakpoints by named criteria" do
      session = start_session
      session.set_line_breakpoint("/tmp/app.rb", 10)
      session.set_catch_breakpoint("MyError")

      result = session.remove_breakpoints_by(exception_class: "MyError")

      expect(result[:text]).to include("Deleted breakpoint #2")
      expect(@server.requests("setExceptionBreakpoints").last.dig("arguments", "exceptionOptions")).to eq([])
    end

    it "reports unknown numbers with the current listing" do
      session = start_session

      result = session.remove_breakpoint(99)

      expect(result[:error]).to be true
      expect(result[:text]).to include("not found")
    end
  end

  describe "execution control" do
    it "auto-removes one-shot breakpoints when their location is hit" do
      dir = Dir.mktmpdir("dap-session")
      file = File.join(dir, "loop.rb")
      File.write(file, "3.times do |i|\n  puts i\nend\n")
      frame = { id: 1, name: "block", line: 2, source: { path: file } }

      session = start_session(frame: frame, on_request: lambda { |srv, req|
        next false unless req["command"] == "continue"

        srv.send_response(req)
        srv.send_event("stopped", { reason: "breakpoint", threadId: 1 })
        true
      })
      session.set_line_breakpoint(file, 2, one_shot: true)

      result = session.continue_execution(timeout: 5)
      handled = session.handle_stop_outcome(result)

      expect(handled[:type]).to eq(:stopped)
      expect(handled[:text]).to include("one-shot breakpoint #1 was hit and removed")
      expect(session.breakpoint_count).to eq(0)
      expect(@server.requests("setBreakpoints").last.dig("arguments", "breakpoints")).to eq([])
    end

    it "builds an exit message when the session terminates" do
      session = start_session(on_request: lambda { |srv, req|
        next false unless req["command"] == "continue"

        srv.send_response(req)
        srv.send_event("exited", { exitCode: 0 })
        srv.send_event("terminated")
        true
      })

      result = session.continue_execution(timeout: 5)
      handled = session.handle_stop_outcome(result, exit_header: "Program finished execution.")

      expect(handled[:type]).to eq(:terminated)
      expect(handled[:text]).to include("Program finished execution.")
    end
  end

  describe "#context_text" do
    it "renders location, variables, call stack, and breakpoints" do
      dir = Dir.mktmpdir("dap-session")
      file = File.join(dir, "ctx.rb")
      File.write(file, "a = 1\nb = 2\nc = a + b\n")
      frame = { id: 11, name: "<main>", line: 3, source: { path: file } }

      session = start_session(frame: frame)
      session.set_line_breakpoint(file, 3)

      text = session.context_text

      expect(text).to include("=== Current Location ===")
      expect(text).to include("<main> at #{file}:3")
      expect(text).to include("=== Local Variables ===").and include("a = 1 (Integer)")
      expect(text).to include("=== Instance Variables ===").and include('@greeting = "hi"')
      expect(text).to include("=== Call Stack ===").and include("#0  <main>")
      expect(text).to include("=== Breakpoints ===").and include("#1  BP - Line")
    end
  end

  describe "#validate_condition_syntax" do
    it "returns nil for valid conditions" do
      session = start_session
      expect(session.validate_condition_syntax("x > 1")).to be_nil
    end

    it "returns a warning for syntax errors" do
      session = start_session(evaluate_map: {
        /InstructionSequence\.compile/ => "syntax error, unexpected end-of-input",
      })

      warning = session.validate_condition_syntax("x >")

      expect(warning).to include("WARNING: Condition may have a syntax error")
    end
  end
end
