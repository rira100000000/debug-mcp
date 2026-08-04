# frozen_string_literal: true

require "tmpdir"
require "rbconfig"

# End-to-end tests against a real debug gem process speaking DAP.
#
# Requires a debug gem checkout with exceptionOptions support (the
# dap-exception-options branch). Set DEBUG_MCP_DAP_DEBUG_LIB to its lib/
# directory, or place the checkout at ../debug relative to this repo.
# Skipped automatically when neither is available.
RSpec.describe DebugMcp::DapClient, "integration" do
  DEBUG_LIB = ENV["DEBUG_MCP_DAP_DEBUG_LIB"] ||
              File.expand_path("../../../debug/lib", __dir__)

  def self.debug_gem_available?
    File.exist?(File.join(DEBUG_LIB, "debug/server_dap.rb"))
  end

  def self.exception_options_supported?
    debug_gem_available? &&
      File.read(File.join(DEBUG_LIB, "debug/server_dap.rb")).include?("exceptionOptions")
  end

  before(:all) do
    skip "debug gem checkout not found (set DEBUG_MCP_DAP_DEBUG_LIB)" unless self.class.debug_gem_available?
  end

  TARGET_SCRIPT = <<~RUBY
    class MyError < StandardError; end
    class MySubError < MyError; end

    def add(a, b)
      a + b
    end

    def boom
      raise MySubError, "boom"
    end

    x = add(1, 2)
    begin
      boom
    rescue MyError
    end
    y = x * 10
    y
  RUBY

  attr_reader :client, :pid

  def start_debuggee(source = TARGET_SCRIPT)
    @dir = Dir.mktmpdir("debug-mcp-dap-integ")
    script = File.join(@dir, "target.rb")
    File.write(script, source)
    sock = File.join(@dir, "debuggee.sock")

    # Plain ruby with the checkout on the load path; -r debug/open makes the
    # debuggee open the socket and suspend until a client connects. The env
    # is scrubbed of bundler so the spawned process uses the checkout, not
    # the Gemfile.lock debug version.
    env = {
      "RUBY_DEBUG_SOCK_PATH" => sock,
      "RUBY_DEBUG_NO_COLOR" => "true",
      "RUBYOPT" => nil,
      "BUNDLE_GEMFILE" => nil,
      "BUNDLE_BIN_PATH" => nil,
    }
    @pid = Process.spawn(env, RbConfig.ruby, "-I", DEBUG_LIB, "-r", "debug/open", script,
                         out: File::NULL, err: File::NULL)

    deadline = Time.now + 10
    sleep 0.05 until File.socket?(sock) || Time.now > deadline
    raise "debuggee did not open #{sock}" unless File.socket?(sock)

    @client = DebugMcp::DapClient.new
    # The debuggee is guaranteed to suspend at load (-r debug/open), but a
    # loaded machine can delay its stopped event past the default wait; a
    # premature pause fallback would inject a second stop and break the
    # continue-based assertions. Wait generously instead.
    @client.connect(path: sock, initial_stop_wait: 10)
  end

  after do
    @client&.disconnect rescue nil
    if @pid
      Process.kill("KILL", @pid) rescue nil
      Process.wait(@pid) rescue nil
    end
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  it "connects, reports the initial stop, and evaluates code" do
    result = start_debuggee

    expect(result[:stopped]).not_to be_nil

    body = client.evaluate("21 * 2")
    expect(body["result"]).to eq("42")

    frames = client.stack_trace
    expect(frames.first["source"]["path"]).to end_with("target.rb")
  end

  it "runs console commands through the ,COMMAND passthrough" do
    start_debuggee
    script = client.stack_trace.first["source"]["path"]
    client.set_line_breakpoints(script, [{ line: 5 }])

    output = client.run_debug_command("info breakpoints")
    expect(output).to include("BP - Line").and include("target.rb:5")
  end

  it "sets line breakpoints and stops on them" do
    start_debuggee
    script = client.stack_trace.first["source"]["path"]

    bps = client.set_line_breakpoints(script, [{ line: 5 }]) # inside add
    expect(bps.first["verified"]).to be true

    client.continue_execution
    result = client.wait_for_stopped(timeout: 10)

    expect(result[:type]).to eq(:stopped)
    expect(result[:body]["reason"]).to eq("breakpoint")

    frames = client.stack_trace
    expect(frames.first["name"]).to include("add")
    expect(client.evaluate("a + b")["result"]).to eq("3")
  end

  it "catches an arbitrary exception class via exceptionOptions (subclasses included)" do
    if !self.class.exception_options_supported?
      skip "debug gem checkout does not support exceptionOptions"
    end

    start_debuggee

    bps = client.set_exception_breakpoints(["MyError"])
    expect(bps.first["verified"]).to be true

    client.continue_execution
    result = client.wait_for_stopped(timeout: 10)

    expect(result[:type]).to eq(:stopped)
    expect(result[:body]["reason"]).to eq("exception")
    # MySubError was raised but only its ancestor MyError was registered:
    # stopping here proves the console-catch style ancestor matching.
    expect(result[:body]["description"]).to include("MySubError")

    frames = client.stack_trace
    expect(frames.first["name"]).to include("boom")
  end

  it "observes session termination when the program finishes" do
    start_debuggee

    client.continue_execution
    result = client.wait_for_stopped(timeout: 10)

    expect(result[:type]).to eq(:terminated)
  end
end
