# frozen_string_literal: true

require "tmpdir"

# End-to-end: drive the MCP tools over a DAP session against a real debug
# gem process. Uses the same checkout detection as dap_client_integration_spec.
RSpec.describe "MCP tools over DAP (integration)" do
  DEBUG_LIB = ENV["DEBUG_MCP_DAP_DEBUG_LIB"] || File.expand_path("../../../debug/lib", __dir__)
  DEBUG_EXE = File.expand_path("../exe", DEBUG_LIB)

  def self.debug_gem_available?
    File.exist?(File.join(DEBUG_LIB, "debug/server_dap.rb")) &&
      File.exist?(File.join(DEBUG_EXE, "rdbg"))
  end

  before(:all) do
    skip "debug gem checkout not found (set DEBUG_MCP_DAP_DEBUG_LIB)" unless self.class.debug_gem_available?
  end

  TARGET_SOURCE = <<~RUBY
    class MyError < StandardError; end
    class MySubError < MyError; end

    def add(a, b)
      a + b
    end

    def boom
      raise MySubError, "boom"
    end

    x = add(1, 2)
    puts "sum=\#{x}"
    begin
      boom
    rescue MyError
    end
    puts "done"
  RUBY

  ADD_BODY_LINE = 5    # a + b
  RAISE_LINE = 9       # raise MySubError

  attr_reader :manager, :server_context, :script

  before do
    @manager = DebugMcp::SessionManager.new
    @server_context = { session_manager: @manager }
    @dir = Dir.mktmpdir("dap-tools-integ")
    @script = File.join(@dir, "target.rb")
    File.write(@script, TARGET_SOURCE)

    # Make the spawned `rdbg` resolve to the checkout (exe on PATH, lib on
    # the load path via RUBYOPT, inherited by the debuggee).
    @saved_env = { "PATH" => ENV["PATH"], "RUBYOPT" => ENV["RUBYOPT"] }
    ENV["PATH"] = "#{DEBUG_EXE}:#{ENV['PATH']}"
    ENV["RUBYOPT"] = "-I#{DEBUG_LIB}"
  end

  after do
    @manager&.disconnect_all
    @saved_env&.each { |k, v| ENV[k] = v }
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  # No protocol: param — DAP is the default; these tests double as the
  # default-protocol verification.
  def run_script(**params)
    DebugMcp::Tools::RunScript.call(file: script, server_context: server_context, **params)
  end

  it "runs the full debug loop: breakpoint, evaluate, context, step, catch, exit" do
    # --- run_script with an initial line breakpoint
    response = run_script(breakpoints: ["#{script}:#{ADD_BODY_LINE}"])
    text = response_text(response)

    expect(text).to include("protocol: DAP")
    expect(text).to include("Set 1 initial breakpoint(s)")
    expect(text).to include("Stop by: breakpoint")
    expect(text).to include("target.rb:#{ADD_BODY_LINE}")

    # --- evaluate in the breakpoint frame
    eval_response = DebugMcp::Tools::EvaluateCode.call(code: "a + b", server_context: server_context)
    expect(response_text(eval_response)).to eq("3")

    # --- stdout capture
    puts_response = DebugMcp::Tools::EvaluateCode.call(
      code: "puts 'probe'; :done", server_context: server_context,
    )
    expect(response_text(puts_response)).to include("Return value:\n:done")
    expect(response_text(puts_response)).to include("Captured stdout:\nprobe")

    # --- context
    ctx = response_text(DebugMcp::Tools::GetContext.call(server_context: server_context))
    expect(ctx).to include("=== Current Location ===")
    expect(ctx).to include("a = 1")
    expect(ctx).to include("b = 2")
    expect(ctx).to include("=== Breakpoints ===")
    expect(ctx).to include("BP - Line")

    # --- step over inside add
    step = response_text(DebugMcp::Tools::Next.call(server_context: server_context))
    expect(step).to include("Stop by: step")

    # --- replace the line breakpoint with an exception breakpoint (catch)
    remove = response_text(DebugMcp::Tools::RemoveBreakpoint.call(all: true, server_context: server_context))
    expect(remove).to include("Deleted all 1 breakpoint(s)")

    catch_bp = response_text(DebugMcp::Tools::SetBreakpoint.call(
      exception_class: "MyError", server_context: server_context,
    ))
    expect(catch_bp).to include('BP - Catch  "MyError"')

    # --- continue to the raise (MySubError caught via ancestor MyError)
    stop = response_text(DebugMcp::Tools::ContinueExecution.call(server_context: server_context))
    expect(stop).to include("Stop by: exception")
    expect(stop).to include("MySubError")
    expect(stop).to include("target.rb:#{RAISE_LINE}")

    # --- run to completion; exit report carries the captured stdout
    remove_all = response_text(DebugMcp::Tools::RemoveBreakpoint.call(all: true, server_context: server_context))
    expect(remove_all).to include("Deleted all 1 breakpoint(s)")

    exit_text = response_text(DebugMcp::Tools::ContinueExecution.call(server_context: server_context))
    expect(exit_text).to include("Program finished execution.")
    expect(exit_text).to include("Exit status: 0 (success)")
    expect(exit_text).to include("sum=3")
    expect(exit_text).to include("done")
  end

  it "runs a script without breakpoints to completion and reports its output" do
    response = run_script
    text = response_text(response)

    expect(text).to include("Program finished before hitting any breakpoint.")
    expect(text).to include("sum=3")
  end

  it "runs run_debug_command through the ,COMMAND passthrough" do
    run_script(breakpoints: ["#{script}:#{ADD_BODY_LINE}"])

    output = response_text(DebugMcp::Tools::RunDebugCommand.call(
      command: "info breakpoints", server_context: server_context,
    ))

    expect(output).to include("BP - Line")
    expect(output).to include("target.rb:#{ADD_BODY_LINE}")
  end

  it "disconnects cleanly" do
    run_script(breakpoints: ["#{script}:#{ADD_BODY_LINE}"])

    text = response_text(DebugMcp::Tools::Disconnect.call(server_context: server_context))

    expect(text).to include("Disconnected from session.")
    expect(manager.active_sessions).to be_empty
  end

  it "restores recorded breakpoints into a new DAP session" do
    first = response_text(run_script(breakpoints: ["#{script}:#{ADD_BODY_LINE}"]))
    expect(first).to include("Set 1 initial breakpoint(s)")

    response_text(DebugMcp::Tools::Disconnect.call(server_context: server_context))

    second = response_text(run_script(restore_breakpoints: true))

    expect(second).to include("Restored 1 breakpoint(s) from previous session")
    expect(second).to include("break #{script}:#{ADD_BODY_LINE} -> #1  BP - Line")
    expect(second).to include("Stop by: breakpoint")
    expect(second).to include("target.rb:#{ADD_BODY_LINE}")
  end

  it "reads files through the debug session for remote connections" do
    # Simulate a Docker-style connection: TCP + remote: true means the
    # debuggee's file system is treated as unreachable, so read_file goes
    # through in-process evaluation. The target here is local, which makes
    # the equivalence testable.
    port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }
    env = { "RUBY_DEBUG_NO_COLOR" => "true", "RUBYOPT" => nil, "BUNDLE_GEMFILE" => nil,
            "BUNDLE_BIN_PATH" => nil, "RUBY_DEBUG_OPEN" => "true",
            "RUBY_DEBUG_PORT" => port.to_s, "RUBY_DEBUG_HOST" => "127.0.0.1" }
    File.write(script, "sleep 60\n")
    @pid = Process.spawn(env, RbConfig.ruby, "-I", DEBUG_LIB, "-r", "debug/open", script,
                         out: File::NULL, err: File::NULL)

    connected = false
    20.times do
      TCPSocket.new("127.0.0.1", port).close
      connected = true
      break
    rescue Errno::ECONNREFUSED
      sleep 0.25
    end
    raise "debuggee did not listen" unless connected

    text = response_text(DebugMcp::Tools::Connect.call(
      port: port, remote: true, server_context: server_context,
    ))
    expect(text).to include("Connected to debug session (protocol: DAP)")

    session = manager.client(nil)
    expect(session.remote).to be true

    read = response_text(DebugMcp::Tools::ReadFile.call(
      path: script, server_context: server_context,
    ))
    expect(read).to include("[remote]")
    expect(read).to include("sleep 60")
  ensure
    if @pid
      Process.kill("KILL", @pid) rescue nil
      Process.wait(@pid) rescue nil
      @pid = nil
    end
  end

  describe "trigger_request against a webrick server" do
    def webrick_source(port)
      <<~RUBY
        require "webrick"

        class Greeter
          def greeting(name)
            msg = "hello \#{name}"
            msg.upcase
          end
        end

        server = WEBrick::HTTPServer.new(
          Port: #{port}, BindAddress: "127.0.0.1",
          Logger: WEBrick::Log.new(File::NULL), AccessLog: [],
        )
        server.mount_proc("/greet") do |req, res|
          res.body = Greeter.new.greeting(req.query["name"] || "world")
        end
        server.start
      RUBY
    end

    GREETING_UPCASE_LINE = 6 # msg.upcase

    def find_free_port
      server = TCPServer.new("127.0.0.1", 0)
      port = server.addr[1]
      server.close
      port
    end

    def wait_for_listen(port, timeout: 10)
      deadline = Time.now + timeout
      loop do
        TCPSocket.new("127.0.0.1", port).close
        return true
      rescue Errno::ECONNREFUSED, Errno::ETIMEDOUT
        raise "server did not listen on #{port}" if Time.now > deadline

        sleep 0.1
      end
    end

    it "hits a breakpoint mid-request and returns the HTTP response on continue" do
      http_port = find_free_port
      File.write(script, webrick_source(http_port))

      # The server blocks in webrick's accept loop, so run_script reports it
      # as running after the no-breakpoint grace wait.
      text = response_text(run_script)
      expect(text).to include("The script is running")

      wait_for_listen(http_port)

      bp = response_text(DebugMcp::Tools::SetBreakpoint.call(
        file: script, line: GREETING_UPCASE_LINE, server_context: server_context,
      ))
      expect(bp).to include("BP - Line")

      stop = response_text(DebugMcp::Tools::TriggerRequest.call(
        method: "GET", url: "http://127.0.0.1:#{http_port}/greet?name=dap",
        server_context: server_context,
      ))
      expect(stop).to include("request sent")
      expect(stop).to include("Breakpoint hit:")
      expect(stop).to include("target.rb:#{GREETING_UPCASE_LINE}")

      value = response_text(DebugMcp::Tools::EvaluateCode.call(
        code: "msg", server_context: server_context,
      ))
      expect(value).to eq('"hello dap"')

      done = response_text(DebugMcp::Tools::ContinueExecution.call(server_context: server_context))
      expect(done).to include("--- HTTP Response ---")
      expect(done).to include("HELLO DAP")
    end

    it "returns the HTTP response directly when no breakpoint is hit" do
      http_port = find_free_port
      File.write(script, webrick_source(http_port))
      run_script
      wait_for_listen(http_port)

      text = response_text(DebugMcp::Tools::TriggerRequest.call(
        method: "GET", url: "http://127.0.0.1:#{http_port}/greet",
        server_context: server_context,
      ))

      expect(text).to include("No breakpoint hit")
      expect(text).to include("HELLO WORLD")
    end
  end
end
