# Changelog

## Unreleased

### Changed

- **DAP is now the default protocol** — `connect` and `run_script` speak the Debug
  Adapter Protocol unless `protocol: "console"` is passed. The console text protocol
  is deprecated and will be removed after the DAP verification period.
- **`remote: true` is now required for Docker targets over TCP** (previously TCP
  implied remote). The default assumes a local process so that breakpoint source
  paths resolve; containers need the explicit flag for both TCP and Unix-socket
  connections. Without it, breakpoints fail to verify with a clear message.

### Features

- **Trap-context auto-escape for `trigger_request` on DAP sessions** — attaching to a
  running Rails/Puma process pauses it in signal trap context, where the event
  subscriber cannot be installed (Zeitwerk restriction). `trigger_request` now arms a
  temporary `ActionController::Metal#dispatch` breakpoint and uses the request itself
  as the escape trigger: the dispatch stop runs in normal context *before*
  `start_processing` fires, so the subscriber is installed there and **the first
  request already gets the full Rails Events section**. The temporary breakpoint is
  removed before continuing to the user's breakpoints. `connect` reports when the
  attach-pause landed in trap context.

- **Remote (Docker) support for DAP sessions** — `connect(protocol: "dap",
  remote: true)` (auto-detected for TCP) marks the session as remote:
  `read_file`/`list_files`/`get_source` fetch through in-process evaluation, and the
  session reaper no longer signals the (meaningless on the host) container PID —
  socket liveness decides instead. The reaper fix also applies to console remote
  sessions.

- **Breakpoint restoration across DAP sessions** — `restore_breakpoints: true` on
  `connect`/`run_script` now works on DAP sessions. Specs are recorded in the shared
  console-command format (`break file:line [if: cond]`, `break Class#method`,
  `catch Class`), so breakpoints carry over between console and DAP sessions in
  either direction.

- **All remaining tools work on DAP sessions** — `trigger_request` (concurrent HTTP +
  breakpoint wait, pending-response handoff to `continue_execution`, CSRF handling,
  Rails log capture, and the structured Rails Events section), `inspect_object`,
  `get_source`, and the `rails_*` tools now run natively on DAP. The shared helpers
  (`RailsHelper.eval_expr` / `run_base64_script`, `NotificationsSubscriber`) became
  protocol-aware, so both protocols use one code path at the tool level. Verified
  end-to-end against a real Rails 8.1 + Puma app over DAP.

- **Exact value fetching over DAP (`DapSession#eval_string`)** — DAP evaluate
  responses are display previews truncated by the debug gem at ~180 chars
  (`LimitedPP`), which silently corrupted long values (event JSON, file contents,
  captured stdout). Values that must be exact are now staged base64-encoded in the
  debuggee and fetched in under-the-cap slices, with a configurable byte cap.

### Fixed

- **Zeitwerk × signal-trap-context injection failure** — defining the Notifications
  buffer module while paused in signal trap context (the state a DAP attach-pause
  leaves a Rails process in) trips Zeitwerk's `const_added` mutex with ThreadError,
  leaving behind an empty module that the idempotency guard then treated as
  installed — permanently disabling Rails Events until process restart. The
  subscriber now defers installation in trap context (retried automatically from
  the next breakpoint stop, which runs in normal context) and the injection guard
  checks for the buffer's methods, so a leftover empty module heals itself.
  Note: the first `trigger_request` after a trap-context attach reports no Rails
  Events section; subsequent requests get the full set.

- **Experimental DAP sessions for the core debugging loop** — `connect` and `run_script`
  accept `protocol: "dap"`. On a DAP session the core tools run natively on the Debug
  Adapter Protocol: `evaluate_code` (stdout capture, error detection — no Base64/text
  parsing), `set_breakpoint` (line via `setBreakpoints`, **exception classes via the
  DAP-standard `exceptionOptions`** with subclass matching, method via the `,break`
  passthrough), `remove_breakpoint`, `next`/`step`/`finish`/`continue_execution` with
  structured stop reports and exit messages, `get_context` (stackTrace/scopes/variables),
  `run_debug_command` (`,COMMAND` passthrough), `read_file`/`list_files`, and
  `disconnect` (the debug gem itself clears breakpoints and resumes on DAP disconnect).
  Not yet on DAP: `trigger_request`, `inspect_object`, `get_source`, and the `rails_*`
  tools — they return a clear message and the console protocol remains the default.
  Implemented as `DebugMcp::DapSession` (breakpoint registry with stable numbering,
  rendering) on top of `DapClient`; console code paths are unchanged.

- **`DebugMcp::DapClient` — DAP (Debug Adapter Protocol) client foundation** — A new
  client that speaks DAP to the debug gem over the same UNIX socket / TCP connection
  the console protocol uses (the debug gem switches protocols based on the greeting,
  so `rdbg --open` targets work unchanged). This is the first step of migrating
  debug-mcp off the console UI protocol and its text-parsing/protocol-desync
  workarounds. Not yet wired into the MCP tools.

  Covered: initialize/attach/configurationDone handshake, frame-scoped `evaluate`,
  line breakpoints (`setBreakpoints`), **arbitrary exception class catch via the
  DAP-standard `exceptionOptions`** (requires a debug gem with `supportsExceptionOptions`;
  subclasses are caught via ancestor matching like the console `catch` command),
  stepping/continue/pause with `stopped`-event tracking, stackTrace/scopes/variables,
  console command passthrough via the experimental `,COMMAND` evaluate syntax, and
  output event collection. Duplicate attach-time `stopped` events (a debug gem race)
  are deduplicated client-side.

## 0.2.0 — 2026-05-14

### Features

- **Structured Rails event capture in `trigger_request`** — The response now includes
  a `Rails Events` section with SQL queries, rendered templates, cache operations,
  enqueued jobs, and request lifecycle info, sourced from `ActiveSupport::Notifications`.
  LLM agents can detect N+1 queries, verify cache effectiveness, and track side-effects
  using structured data instead of parsing log text.

  How it works: debug-mcp injects a subscriber into the Rails process via `evaluate_code`
  at first use (idempotent, no gem install needed in the Rails app), tags HTTP requests
  with an auto-generated `X-Request-Id`, and correlates the captured events back to the
  triggering request. Events live in a per-process ring buffer (1000 events) protected
  by a Mutex.

- **Source tagging to separate app execution from debugger inspection** — When
  `evaluate_code` or `inspect_object` is used at a breakpoint, the AR queries they
  fire run on the request thread. Those events are tagged `source: :debug_eval` so
  they don't appear to be part of application execution. The default view shows only
  `:request` events; pass `include_debug_eval: true` to `trigger_request` to see all.
  Implemented via `Thread.current[:_debug_mcp_event_source]` with save/restore so
  nested wrapping is safe.

- **New `trigger_request` options** — `event_limits` (per-category count overrides;
  defaults `sql: 30, render: 20, cache: 20, job: unlimited, logger: 50`; pass `null`
  to disable a limit) and `include_debug_eval` (boolean) for tuning the event output.

### Bug Fixes (pre-release)

- **`SourceTagging.wrap` nested-safety** — The initial implementation saved the
  prior Thread-local value in a local variable, which a nested wrap within the
  same eval overwrote, causing the outer's `ensure` to restore the wrong value.
  Switched to a Thread-local stack (`:_debug_mcp_event_source_stack`) so each
  push/pop pair restores the correct prior source regardless of nesting depth.
  Discovered during real-Rails verification before the 0.2.0 release.

### Internal

- New modules: `DebugMcp::NotificationsSubscriber`, `DebugMcp::EventFormatter`,
  `DebugMcp::SourceTagging`.
- `evaluate_code` and `inspect_object` now wrap user expressions with `SourceTagging.wrap`.

## Renamed: `girb-mcp` → `debug-mcp` (2026-04-28)

This gem was previously released on RubyGems as `girb-mcp`. It has been renamed to
`debug-mcp` to better reflect its purpose: an MCP server for Ruby's debug gem.

The first `debug-mcp` release is **0.1.2** (see entry below for internal-namespace
changes). If you used `girb-mcp`, replace it with `debug-mcp` in your Gemfile and
MCP client config:

```ruby
# Gemfile
gem "debug-mcp"  # was: gem "girb-mcp"
```

```json
// MCP client config
{
  "mcpServers": {
    "debug-mcp": {                // was: "girb-mcp"
      "command": "debug-mcp",     // was: "girb-mcp"
      "args": []
    }
  }
}
```

The executable `girb-rails` was likewise renamed to `debug-rails`.

The version history for 0.1.0 and 0.1.1 below was originally published under the
name `girb-mcp`; the implementation is unchanged.

## 0.1.2 — 2026-04-28

First release under the `debug-mcp` name.

### Changes

- **Rename internal namespace from `girb` to `debug_mcp`** — Globals, symbols, and
  log paths injected into the debugged Ruby process are now namespaced with
  `debug_mcp` to match the gem name:
  - `$_girb_orig_int`, `$_girb_int_at` → `$_debug_mcp_orig_int`, `$_debug_mcp_int_at`
    (SIGINT trap save/restore)
  - `$__girb_err`, `$__girb_cap` → `$__debug_mcp_err`, `$__debug_mcp_cap`
    (`evaluate_code` error capture and stdout redirect)
  - `:girb_health_check` → `:debug_mcp_health_check` (force_reset health probe)
  - `/tmp/girb_debug.log` → `/tmp/debug_mcp.log` (internal debug log)

  This is internal to debug-mcp and does not change any public API. If you wrote
  Ruby code that read these globals from the debugged process directly, update
  the names accordingly.

- **Add `base64` runtime dependency** — `base64` was removed from Ruby's default
  gems in 3.4.0. `debug-mcp` uses `Base64.strict_encode64` to safely transmit
  multi-line / non-ASCII code over the debug gem's line-based protocol, so it is
  now declared explicitly in the gemspec to avoid `LoadError` on Ruby 3.4+.

## 0.1.1 — 2026-03-01

### Bug Fixes

- **Fix stale `pause` protocol messages causing session deadlock on remote connections** — For remote/Docker connections, `auto_repause!` sent 3–4 `pause PID\n` messages but only 1 was consumed; the rest accumulated in the debug gem's read buffer and fired as unexpected SIGURGs after `c` (continue), re-pausing the process with no client connected and blocking future connections. Fixed by adding a `check_paused` method that waits for the process to pause without sending a new `pause` message, and using it for all retry attempts in `auto_repause!`, `disconnect`, and `connect` (force_reset). Now only 1 `pause` message is sent per repause cycle.

- **Fix `auto_repause!` returning true while process is still running** — After `trigger_request` completes without hitting a breakpoint, `auto_repause!` reported success but `@paused` was actually `false`, causing all subsequent operations (`evaluate_code`, `set_breakpoint`, `disconnect`) to fail with "Process is not paused". Root cause: `attempt_trap_escape!` used passive `ensure_paused` (no SIGURG) instead of active `repause` when escape failed, leaving the process unpaused. Fixed by:
  - Using active `repause` in `attempt_trap_escape!` when escape fails
  - Adding recovery repause in `auto_repause!` after failed trap escape
  - Returning actual `client.paused` state from `attempt_repause_after_no_hit` instead of unconditional `true`

## 0.1.0 — 2026-03-01

Initial release.

### Features

- **MCP server** with STDIO and Streamable HTTP transports
- **21 debugging tools**: connect, evaluate_code, inspect_object, get_context, get_source, read_file, list_files, set_breakpoint, remove_breakpoint, continue_execution, step, next, finish, run_script, trigger_request, disconnect, and more
- **Rails integration**: auto-detected rails_info, rails_routes, rails_model tools
- **Docker support**: TCP and Unix socket connections with automatic remote file reading
- **Signal trap context handling**: auto-escape on connect and after trigger_request
- **Code safety checker**: warns about dangerous operations in evaluate_code
- **Session management**: multiple concurrent sessions with automatic timeout cleanup
- **debug-rails CLI**: launch Rails server with debug enabled in one command
