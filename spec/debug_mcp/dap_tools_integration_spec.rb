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

  def run_script(**params)
    DebugMcp::Tools::RunScript.call(file: script, protocol: "dap", server_context: server_context, **params)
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
end
