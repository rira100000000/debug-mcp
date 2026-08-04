# frozen_string_literal: true

require_relative "../support/fake_dap_server"

RSpec.describe DebugMcp::DapClient do
  let(:client) { DebugMcp::DapClient.new }

  after do
    client.disconnect rescue nil
    @server&.close
  end

  def start_server(&on_request)
    @server = FakeDapServer.new(&on_request)
  end

  # Handler snippet: emit a stopped event right after configurationDone,
  # like the debug gem does for a debuggee suspended at load.
  def stop_after_configuration_done(server, req, thread_id: 1, reason: "pause")
    return false unless req["command"] == "configurationDone"

    server.send_response(req)
    server.send_event("stopped", { reason: reason, threadId: thread_id, allThreadsStopped: true })
    true
  end

  describe "#connect" do
    it "performs the initialize/attach/configurationDone handshake" do
      server = start_server { |srv, req| stop_after_configuration_done(srv, req) }

      result = client.connect(path: server.path)

      expect(result[:success]).to be true
      expect(server.requests.map { |r| r["command"] }.first(3))
        .to eq(%w[initialize attach configurationDone])
      expect(client.connected?).to be true
      expect(client.capabilities["supportsExceptionOptions"]).to be true
    end

    it "reports the initial stopped event for a debuggee suspended at load" do
      server = start_server { |srv, req| stop_after_configuration_done(srv, req, reason: "pause") }

      result = client.connect(path: server.path)

      expect(result[:stopped]).to include("reason" => "pause", "threadId" => 1)
      expect(client.stopped?).to be true
      expect(client.thread_id).to eq(1)
    end

    it "sends localfs: true for UNIX socket connections" do
      server = start_server { |srv, req| stop_after_configuration_done(srv, req) }

      client.connect(path: server.path)

      attach = server.requests("attach").first
      expect(attach.dig("arguments", "localfs")).to be true
    end

    it "falls back to an explicit pause request when no stopped event arrives" do
      server = start_server do |srv, req|
        if req["command"] == "pause"
          srv.send_response(req)
          srv.send_event("stopped", { reason: "pause", threadId: 1, allThreadsStopped: true })
          true
        else
          false
        end
      end

      result = client.connect(path: server.path, initial_stop_wait: 0.1)

      expect(server.requests("pause")).not_to be_empty
      expect(result[:stopped]).to include("reason" => "pause")
      expect(client.stopped?).to be true
    end

    it "skips the pause fallback when pause: false" do
      server = start_server

      result = client.connect(path: server.path, pause: false, initial_stop_wait: 0.1)

      expect(result[:stopped]).to be_nil
      expect(server.requests("pause")).to be_empty
      expect(client.connected?).to be true
      expect(client.stopped?).to be false
    end

    it "raises ConnectionError when the socket does not exist" do
      expect { client.connect(path: "/nonexistent/dap.sock") }
        .to raise_error(DebugMcp::ConnectionError, /Socket not found/)
    end
  end

  describe "#evaluate" do
    it "evaluates with an explicit frameId" do
      server = start_server do |srv, req|
        case req["command"]
        when "configurationDone" then stop_after_configuration_done(srv, req)
        when "evaluate"
          srv.send_response(req, body: { result: "3", type: "Integer", variablesReference: 0 })
          true
        else false
        end
      end
      client.connect(path: server.path)

      body = client.evaluate("1 + 2", frame_id: 42)

      expect(body["result"]).to eq("3")
      expect(server.requests("evaluate").first["arguments"])
        .to include("expression" => "1 + 2", "frameId" => 42, "context" => "repl")
    end

    it "fetches the current top frame via stackTrace when frame_id is omitted" do
      server = start_server do |srv, req|
        case req["command"]
        when "configurationDone" then stop_after_configuration_done(srv, req, thread_id: 7)
        when "stackTrace"
          srv.send_response(req, body: { stackFrames: [{ id: 99, name: "foo", line: 5 }] })
          true
        when "evaluate"
          srv.send_response(req, body: { result: ":ok", variablesReference: 0 })
          true
        else false
        end
      end
      client.connect(path: server.path)

      client.evaluate("some_expr")

      stack_req = server.requests("stackTrace").first
      expect(stack_req["arguments"]).to include("threadId" => 7, "levels" => 1)
      expect(server.requests("evaluate").first.dig("arguments", "frameId")).to eq(99)
    end

    it "caches the frame id until the next resume" do
      server = start_server do |srv, req|
        case req["command"]
        when "configurationDone" then stop_after_configuration_done(srv, req)
        when "stackTrace"
          srv.send_response(req, body: { stackFrames: [{ id: 1, name: "foo", line: 1 }] })
          true
        when "evaluate"
          srv.send_response(req, body: { result: "x", variablesReference: 0 })
          true
        else false
        end
      end
      client.connect(path: server.path)

      client.evaluate("a")
      client.evaluate("b")
      expect(server.requests("stackTrace").size).to eq(1)

      client.step_over
      server.send_event("stopped", { reason: "step", threadId: 1 })
      client.wait_for_stopped(timeout: 2)

      client.evaluate("c")
      expect(server.requests("stackTrace").size).to eq(2)
    end

    it "raises SessionError when the response reports failure" do
      server = start_server do |srv, req|
        case req["command"]
        when "configurationDone" then stop_after_configuration_done(srv, req)
        when "evaluate"
          srv.send_response(req, success: false, message: "Failed", body: { result: "can't evaluate" })
          true
        else false
        end
      end
      client.connect(path: server.path)

      expect { client.evaluate("boom", frame_id: 1) }
        .to raise_error(DebugMcp::SessionError, /can't evaluate/)
    end

    it "raises SessionError when not connected" do
      expect { client.evaluate("1") }
        .to raise_error(DebugMcp::SessionError, /Not connected/)
    end
  end

  describe "#set_exception_breakpoints" do
    it "registers arbitrary exception classes via exceptionOptions" do
      server = start_server do |srv, req|
        case req["command"]
        when "configurationDone" then stop_after_configuration_done(srv, req)
        when "setExceptionBreakpoints"
          srv.send_response(req, body: { breakpoints: [{ verified: true }, { verified: true }] })
          true
        else false
        end
      end
      client.connect(path: server.path)

      result = client.set_exception_breakpoints(%w[MyError ActiveRecord::RecordNotFound])

      expect(result.size).to eq(2)
      args = server.requests("setExceptionBreakpoints").first["arguments"]
      expect(args["filters"]).to eq([])
      expect(args["exceptionOptions"]).to eq([
        { "path" => [{ "names" => ["MyError"] }], "breakMode" => "always" },
        { "path" => [{ "names" => ["ActiveRecord::RecordNotFound"] }], "breakMode" => "always" },
      ])
    end

    it "clears exception breakpoints when given an empty list" do
      server = start_server do |srv, req|
        case req["command"]
        when "configurationDone" then stop_after_configuration_done(srv, req)
        when "setExceptionBreakpoints"
          srv.send_response(req, body: { breakpoints: [] })
          true
        else false
        end
      end
      client.connect(path: server.path)

      expect(client.set_exception_breakpoints([])).to eq([])
      args = server.requests("setExceptionBreakpoints").first["arguments"]
      expect(args["exceptionOptions"]).to eq([])
    end
  end

  describe "#set_line_breakpoints" do
    it "sends the full breakpoint set for one source file" do
      server = start_server do |srv, req|
        case req["command"]
        when "configurationDone" then stop_after_configuration_done(srv, req)
        when "setBreakpoints"
          srv.send_response(req, body: { breakpoints: [{ verified: true, line: 10 }] })
          true
        else false
        end
      end
      client.connect(path: server.path)

      result = client.set_line_breakpoints("/app/foo.rb", [{ line: 10, condition: "x > 1" }])

      expect(result.first).to include("verified" => true)
      args = server.requests("setBreakpoints").first["arguments"]
      expect(args.dig("source", "path")).to eq("/app/foo.rb")
      expect(args["breakpoints"]).to eq([{ "line" => 10, "condition" => "x > 1" }])
    end
  end

  describe "control requests and #wait_for_stopped" do
    it "continues and observes the next stop" do
      server = start_server do |srv, req|
        case req["command"]
        when "configurationDone" then stop_after_configuration_done(srv, req)
        when "continue"
          srv.send_response(req)
          Thread.new do
            sleep 0.05
            srv.send_event("stopped", { reason: "breakpoint", threadId: 1, description: "BP - Line" })
          end
          true
        else false
        end
      end
      client.connect(path: server.path)

      client.continue_execution
      expect(client.stopped?).to be false

      result = client.wait_for_stopped(timeout: 2)
      expect(result[:type]).to eq(:stopped)
      expect(result[:body]).to include("reason" => "breakpoint")
      expect(client.stopped?).to be true
    end

    it "returns :timeout when nothing stops in time" do
      server = start_server { |srv, req| stop_after_configuration_done(srv, req) }
      client.connect(path: server.path)
      client.continue_execution

      result = client.wait_for_stopped(timeout: 0.2)
      expect(result[:type]).to eq(:timeout)
    end

    it "honors the interrupt_check block" do
      server = start_server { |srv, req| stop_after_configuration_done(srv, req) }
      client.connect(path: server.path)
      client.continue_execution

      result = client.wait_for_stopped(timeout: 10) { true }
      expect(result[:type]).to eq(:interrupted)
    end

    it "drops duplicate stopped events buffered before a resume" do
      # The debug gem can announce the same attach-time stop twice (live
      # suspend event + configurationDone synthetic event). The stale
      # duplicate must not be mistaken for the post-continue stop.
      server = start_server do |srv, req|
        case req["command"]
        when "configurationDone"
          srv.send_response(req)
          srv.send_event("stopped", { reason: "pause", threadId: 1, allThreadsStopped: true })
          srv.send_event("stopped", { reason: "pause", threadId: 1, allThreadsStopped: true })
          true
        when "continue"
          srv.send_response(req)
          Thread.new do
            sleep 0.05
            srv.send_event("stopped", { reason: "breakpoint", threadId: 1 })
          end
          true
        else false
        end
      end
      client.connect(path: server.path)

      client.continue_execution
      result = client.wait_for_stopped(timeout: 2)

      expect(result[:type]).to eq(:stopped)
      expect(result[:body]["reason"]).to eq("breakpoint")
    end

    it "returns :terminated when the session ends" do
      server = start_server { |srv, req| stop_after_configuration_done(srv, req) }
      client.connect(path: server.path)
      client.continue_execution

      server.send_event("exited", { exitCode: 0 })
      server.send_event("terminated")

      result = client.wait_for_stopped(timeout: 2)
      expect(result[:type]).to eq(:terminated)
      expect(result[:exit_code]).to eq(0)
      expect(client.terminated?).to be true
    end

    it "returns :terminated when the connection closes while waiting" do
      server = start_server { |srv, req| stop_after_configuration_done(srv, req) }
      client.connect(path: server.path)
      client.continue_execution

      Thread.new do
        sleep 0.05
        server.close
      end

      result = client.wait_for_stopped(timeout: 2)
      expect(result[:type]).to eq(:terminated)
    end
  end

  describe "output events" do
    it "buffers output events and returns them via take_output" do
      server = start_server { |srv, req| stop_after_configuration_done(srv, req) }
      client.connect(path: server.path)

      server.send_event("output", { category: "console", output: "hello\n" })
      server.send_event("output", { category: "console", output: "world\n" })
      client.continue_execution # any round-trip reads pending events
      client.wait_for_stopped(timeout: 0.1)

      expect(client.take_output).to eq("hello\nworld\n")
      expect(client.take_output).to eq("")
    end
  end

  describe "#run_debug_command" do
    it "sends the ,COMMAND passthrough and collects its output events" do
      server = start_server do |srv, req|
        case req["command"]
        when "configurationDone" then stop_after_configuration_done(srv, req)
        when "evaluate"
          srv.send_response(req, body: { result: "(rdbg:command) info breakpoints", variablesReference: 0 })
          srv.send_event("output", { category: "console", output: "#0 BP - Line /app/foo.rb:10\n" })
          true
        else false
        end
      end
      client.connect(path: server.path)

      output = client.run_debug_command("info breakpoints", output_idle: 0.1)

      expect(server.requests("evaluate").first.dig("arguments", "expression")).to eq(",info breakpoints")
      expect(output).to include("#0 BP - Line /app/foo.rb:10")
    end
  end

  describe "framing" do
    it "handles messages split across packets and coalesced in one packet" do
      server = start_server do |srv, req|
        case req["command"]
        when "configurationDone" then stop_after_configuration_done(srv, req)
        when "evaluate"
          # Response split into tiny chunks + a stopped event glued directly on.
          response = JSON.generate(
            seq: 1000, type: "response", command: "evaluate",
            request_seq: req["seq"], success: true, message: "Success",
            body: { result: "42", variablesReference: 0 },
          )
          event = JSON.generate(seq: 1001, type: "event", event: "output",
                                body: { category: "console", output: "tail\n" })
          bytes = "Content-Length: #{response.bytesize}\r\n\r\n#{response}" \
                  "Content-Length: #{event.bytesize}\r\n\r\n#{event}"
          bytes.each_char.each_slice(7) { |chunk| srv.write_raw(chunk.join) }
          true
        else false
        end
      end
      client.connect(path: server.path)

      body = client.evaluate("21 * 2", frame_id: 5)

      expect(body["result"]).to eq("42")
      # The glued-on event is picked up by the next read and collected
      # into run_debug_command's drained output.
      output = client.run_debug_command("info", output_idle: 0.1)
      expect(output).to include("tail")
    end
  end

  describe "#disconnect" do
    it "sends a disconnect request and closes the socket" do
      server = start_server { |srv, req| stop_after_configuration_done(srv, req) }
      client.connect(path: server.path)

      client.disconnect

      expect(client.connected?).to be false
      expect(server.wait_for_request("disconnect")).not_to be_nil
    end
  end
end
