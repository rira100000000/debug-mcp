# frozen_string_literal: true

require "socket"
require "json"
require "tmpdir"
require "fileutils"

# Minimal in-process DAP server for DapClient unit tests.
#
# Serves one client on a UNIX domain socket. The default handler answers the
# initialize/attach/configurationDone handshake the same way the debug gem
# does (capabilities response + initialized event). Scenario-specific
# behavior is injected via the on_request block: it receives (server, req)
# and returns true when it fully handled the request, false to fall through
# to the default handling.
class FakeDapServer
  attr_reader :path

  def initialize(&on_request)
    @dir = Dir.mktmpdir("debug-mcp-dap-spec")
    @path = File.join(@dir, "dap.sock")
    @server = UNIXServer.new(@path)
    @on_request = on_request
    @seq = 0
    @requests = []
    @req_mutex = Mutex.new
    @write_mutex = Mutex.new
    @sock = nil
    @thread = Thread.new { run }
    @thread.report_on_exception = false
  end

  def requests(command = nil)
    @req_mutex.synchronize do
      command ? @requests.select { |r| r["command"] == command } : @requests.dup
    end
  end

  def wait_for_request(command, timeout: 2)
    deadline = Time.now + timeout
    while Time.now < deadline
      req = requests(command).first
      return req if req

      sleep 0.01
    end
    nil
  end

  def send_response(req, success: true, message: nil, body: nil)
    msg = {
      seq: next_seq, type: "response",
      command: req["command"], request_seq: req["seq"],
      success: success, message: message || (success ? "Success" : "Failed")
    }
    msg[:body] = body if body
    write_message(msg)
  end

  def send_event(name, body = nil)
    msg = { seq: next_seq, type: "event", event: name }
    msg[:body] = body if body
    write_message(msg)
  end

  # Write raw bytes (for framing edge-case tests).
  def write_raw(bytes)
    @write_mutex.synchronize do
      @sock.write(bytes)
      @sock.flush
    end
  end

  def close
    @sock&.close rescue nil
    @server.close rescue nil
    @thread.join(2)
    begin
      FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
    rescue Errno::ENOENT
      # Another concurrent close already removed it.
    end
  end

  private

  def next_seq
    @write_mutex.synchronize { @seq += 1 }
  end

  def run
    @sock = @server.accept
    loop do
      req = read_message
      break unless req

      @req_mutex.synchronize { @requests << req }
      handle(req)
    end
  rescue IOError, EOFError, Errno::EPIPE, Errno::ECONNRESET
    # Client went away — test is done with us.
  end

  def handle(req)
    return if @on_request&.call(self, req)

    case req["command"]
    when "initialize"
      send_response(req, body: {
        supportsExceptionOptions: true,
        supportsExceptionFilterOptions: true,
      })
      send_event("initialized")
    else
      send_response(req)
    end
  end

  def read_message
    header = @sock.gets("\r\n\r\n")
    return nil unless header
    return nil unless header =~ /Content-Length:\s*(\d+)/

    JSON.parse(@sock.read(::Regexp.last_match(1).to_i))
  end

  def write_message(hash)
    json = JSON.generate(hash)
    @write_mutex.synchronize do
      @sock.write("Content-Length: #{json.bytesize}\r\n\r\n#{json}")
      @sock.flush
    end
  end
end
