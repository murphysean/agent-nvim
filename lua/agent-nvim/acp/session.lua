--- ACP session: glue between a shared (or dedicated) JSON-RPC connection and
--- the editor's chat / assist UI.
---
--- By default (`opts.shared ~= false`), multiple Session instances with the same
--- spawn config multiplex onto ONE pooled ACP process via `agent-nvim.acp.pool`,
--- routing `session/update` and `session/request_permission` strictly by
--- `sessionId`. Pass `shared = false` to spawn an isolated dedicated process.

local Connection = require("agent-nvim.acp.connection")
local pool = require("agent-nvim.acp.pool")
local bridge = require("agent-nvim.bridge")

local M = {}

local PROTOCOL_VERSION = 1

local Session = {}
Session.__index = Session

--- opts:
---   spawn         { command, args, env }    — how to launch the agent
---   cwd           string                    — working directory for the session
---   shared        boolean (default true)    — share a pooled ACP process
---   include_bridge boolean (default true)   — pass agent-nvim MCP server in mcpServers
---   plugin_dir    string                    — path to plugin root (for bin/...)
---   client_info   { name, version }         — sent in initialize.clientInfo
---   system_prompt { mode, key?, text }      — optional system prompt guidance
---   mode          string                    — optional ACP session mode to select
---                                             after session/new (e.g. a Kiro agent)
---   on_update     fn(update_obj)            — session/update notification stream
---   on_status     fn(state, info)           — connecting | ready | error | exited
---   on_permission fn(params, respond)       — session/request_permission handler
function M.new(opts)
  assert(opts and opts.spawn and opts.spawn.command, "Session.new: spawn.command required")
  assert(opts.plugin_dir, "Session.new: plugin_dir required (for bridge script path)")
  return setmetatable({
    _opts = opts,
    _shared = opts.shared ~= false,
    _pool_entry = nil,
    _conn = nil,
    _session_id = nil,
    _bridge_token = nil,
    _agent_capabilities = nil,
    _agent_info = nil,
    _state = "idle", -- idle | connecting | initialized | ready | exited | error
    _current_turn = nil, -- per-turn data while a session/prompt is in flight
  }, Session)
end

function Session:_set_state(state, info)
  self._state = state
  if self._opts.on_status then
    pcall(self._opts.on_status, state, info)
  end
end

function Session:_build_mcp_servers()
  local servers = {}
  if self._opts.include_bridge ~= false then
    local server = require("agent-nvim.server")
    local url = server.url()
    if url then
      local headers = {}
      local token = server.auth_token()
      if token and token ~= "" then
        table.insert(headers, { name = "Authorization", value = "Bearer " .. token })
      end
      table.insert(servers, {
        name = "agent-nvim",
        type = "http",
        url = url,
        headers = headers,
      })
    else
      local servername = vim.v.servername
      if not servername or servername == "" then
        if self._opts.on_status then
          pcall(
            self._opts.on_status,
            "warning",
            "v:servername is empty and HTTP server not running; agent-nvim bridge skipped"
          )
        end
      else
        local token = bridge.mint(self._opts.spawn_id or "acp-session")
        self._bridge_token = token
        local script = self._opts.plugin_dir .. "/bin/agent-stdio-bridge.lua"
        table.insert(servers, {
          name = "agent-nvim",
          command = vim.v.progpath,
          args = { "--headless", "-l", script },
          env = {
            { name = "AGENT_NVIM_TARGET", value = servername },
            { name = "AGENT_NVIM_AUTH", value = token },
          },
        })
      end
    end
  end
  for _, extra in ipairs(self._opts.extra_mcp_servers or {}) do
    table.insert(servers, extra)
  end
  return servers
end

function Session:_handle_update(params)
  if self._opts.on_update then
    pcall(self._opts.on_update, params)
  end
end

function Session:_handle_permission(params, respond)
  if self._opts.on_permission then
    self._opts.on_permission(params, respond)
  else
    respond({ outcome = { outcome = "selected", optionId = "reject-once" } })
  end
end

function Session:_handle_exit(code, signal)
  if self._bridge_token then
    bridge.revoke(self._bridge_token)
    self._bridge_token = nil
  end
  self._conn = nil
  self._pool_entry = nil
  self:_set_state("exited", { code = code, signal = signal })
  if self._current_turn and self._current_turn.cb then
    local turn_cb = self._current_turn.cb
    self._current_turn = nil
    turn_cb({ code = -32099, message = "agent exited mid-turn" }, nil)
  end
end

function Session:_dispatch_inbound_request(method, params, respond)
  if method == "fs/read_text_file" then
    require("agent-nvim.acp.fs").read_text_file(params, respond)
    return
  end
  if method == "fs/write_text_file" then
    require("agent-nvim.acp.fs").write_text_file(params, respond)
    return
  end
  if method == "terminal/create" then
    require("agent-nvim.acp.terminal").create(params, respond)
    return
  end
  if method == "terminal/output" then
    require("agent-nvim.acp.terminal").output(params, respond)
    return
  end
  if method == "terminal/wait_for_exit" then
    require("agent-nvim.acp.terminal").wait_for_exit(params, respond)
    return
  end
  if method == "terminal/kill" then
    require("agent-nvim.acp.terminal").kill(params, respond)
    return
  end
  if method == "terminal/release" then
    require("agent-nvim.acp.terminal").release(params, respond)
    return
  end
  if method == "session/request_permission" then
    self:_handle_permission(params, respond)
    return
  end
  respond({ code = -32601, message = "Method not found: " .. method }, true)
end

local function dispatch_notification(self, method, params)
  if method == "session/update" then
    self:_handle_update(params)
  end
end

--- Connect to (or spawn) the agent and run initialize. Calls cb(err) on completion.
function Session:start(cb)
  if self._conn then
    if cb then
      cb({ code = -32000, message = "session already started" })
    end
    return
  end
  self:_set_state("connecting")

  if self._shared then
    pool.acquire({
      spawn = self._opts.spawn,
      cwd = self._opts.cwd,
      client_info = self._opts.client_info,
    }, function(err, entry)
      if err or not entry then
        self:_set_state("error", err or "pool acquire failed")
        if cb then
          cb(err or { code = -32099, message = "pool acquire failed" })
        end
        return
      end
      self._pool_entry = entry
      self._conn = entry.conn
      self._agent_capabilities = entry.agent_capabilities or {}
      self._agent_info = entry.agent_info or {}
      pool.attach_subscriber(entry, self)
      self:_set_state("initialized", entry.init_result)
      if cb then
        cb(nil, entry.init_result)
      end
    end)
    return
  end

  self._conn = Connection.new({
    command = self._opts.spawn.command,
    args = self._opts.spawn.args or {},
    env = self._opts.spawn.env or {},
    cwd = self._opts.cwd,
    on_notification = function(method, params)
      dispatch_notification(self, method, params)
    end,
    on_request = function(method, params, respond)
      self:_dispatch_inbound_request(method, params, respond)
    end,
    on_exit = function(code, signal)
      self:_handle_exit(code, signal)
    end,
    on_stderr = self._opts.on_stderr,
  })

  if not self._conn:start() then
    self:_set_state("error", "spawn failed")
    if cb then
      cb({ code = -32099, message = "spawn failed" })
    end
    return
  end

  self._conn:request("initialize", {
    protocolVersion = PROTOCOL_VERSION,
    clientCapabilities = {},
    clientInfo = self._opts.client_info or { name = "agent-nvim", version = "1.0.0" },
  }, function(result, err)
    if err then
      self:_set_state("error", err)
      if cb then
        cb(err)
      end
      return
    end
    self._agent_capabilities = result and result.agentCapabilities or {}
    self._agent_info = result and result.agentInfo or {}
    self:_set_state("initialized", result)
    if cb then
      cb(nil, result)
    end
  end)
end

function Session:_supports_std_system_prompt()
  local sc = self._agent_capabilities and self._agent_capabilities.sessionCapabilities
  return type(sc) == "table" and sc.systemPrompt ~= nil
end

function Session:_supports_goose_system_prompt()
  local name = self._agent_info and self._agent_info.name
  if type(name) == "string" and name:lower():match("^goose") then
    return true
  end
  local meta = self._agent_capabilities and self._agent_capabilities._meta
  return type(meta) == "table" and meta.goose ~= nil
end

function Session:_supports_session_close()
  local sc = self._agent_capabilities and self._agent_capabilities.sessionCapabilities
  return type(sc) == "table" and sc.close ~= nil
end

--- Dynamically append (keyed) or replace (`mode = "set"`) the session's system
--- prompt when the ACP agent supports it. Calls cb(err) when done.
function Session:set_system_prompt(opts, cb)
  if not self._session_id or not self._conn or not self._conn:is_alive() then
    if cb then
      cb({ code = -32000, message = "session not created" })
    end
    return
  end
  if not self:_supports_goose_system_prompt() then
    if cb then
      cb(nil)
    end
    return
  end

  local mode = (opts and opts.mode) or "append"
  local params = {
    sessionId = self._session_id,
    mode = mode,
    text = (opts and opts.text) or "",
  }
  if mode == "append" then
    params.key = (opts and opts.key) or "agent-nvim"
  end

  self._conn:request("_goose/unstable/session/system-prompt/set", params, function(_, err)
    if err and err.code == -32601 then
      err = nil
    end
    if cb then
      cb(err)
    end
  end)
end

--- Create the ACP session (after start). Calls cb(err, session_id).
function Session:create(cb)
  if not self._conn or not self._conn:is_alive() then
    if cb then
      cb({ code = -32000, message = "not started" })
    end
    return
  end
  if self._session_id then
    if cb then
      cb(nil, self._session_id)
    end
    return
  end

  local sp = self._opts.system_prompt
  local req_params = {
    cwd = self._opts.cwd,
    mcpServers = self:_build_mcp_servers(),
  }
  local sent_in_new = false
  if type(sp) == "table" and type(sp.text) == "string" and sp.text ~= "" and self:_supports_std_system_prompt() then
    req_params.systemPrompt = {
      mode = sp.mode == "set" and "override" or "append",
      content = { { type = "text", text = sp.text } },
    }
    sent_in_new = true
  end

  self._conn:request("session/new", req_params, function(result, err)
    if err then
      self:_set_state("error", err)
      if cb then
        cb(err)
      end
      return
    end
    self._session_id = result and result.sessionId
    if self._pool_entry and self._session_id then
      pool.register_session(self._pool_entry, self._session_id, self)
    end

    local function finalize()
      self:_set_state("ready", { sessionId = self._session_id })
      if cb then
        cb(nil, self._session_id)
      end
    end

    local function apply_system_prompt()
      if not sent_in_new and type(sp) == "table" and type(sp.text) == "string" and sp.text ~= "" then
        self:set_system_prompt(sp, function(sp_err)
          if sp_err and self._opts.on_status then
            pcall(
              self._opts.on_status,
              "warning",
              "system prompt update failed: " .. tostring(sp_err.message or sp_err)
            )
          end
          finalize()
        end)
        return
      end
      finalize()
    end

    self:_apply_mode(result and result.modes, apply_system_prompt)
  end)
end

--- Select the configured ACP session mode (opts.mode) if the agent offers it.
--- Agents such as Kiro expose custom agent profiles as modes, which is how a
--- profile's prompt and tool restrictions get applied over ACP. A missing or
--- rejected mode is reported as a warning and the session continues in the
--- agent's default mode. Calls done() when finished.
function Session:_apply_mode(modes, done)
  local want = self._opts.mode
  if type(want) ~= "string" or want == "" then
    return done()
  end
  local function warn(msg)
    if self._opts.on_status then
      pcall(self._opts.on_status, "warning", msg)
    end
  end
  local available = type(modes) == "table" and modes.availableModes or nil
  if type(available) ~= "table" then
    warn(string.format("agent does not advertise session modes; acp.mode = %q ignored", want))
    return done()
  end
  if modes.currentModeId == want then
    return done()
  end
  local found = false
  local ids = {}
  for _, m in ipairs(available) do
    if type(m) == "table" and m.id then
      table.insert(ids, m.id)
      if m.id == want then
        found = true
      end
    end
  end
  if not found then
    warn(string.format("acp.mode %q not offered by agent (available: %s)", want, table.concat(ids, ", ")))
    return done()
  end
  self._conn:request("session/set_mode", { sessionId = self._session_id, modeId = want }, function(_, err)
    if err then
      warn(string.format("session/set_mode %q failed: %s", want, tostring(err.data or err.message or err)))
    end
    done()
  end)
end

--- Send a user prompt. content_blocks: array of { type="text", text=... } or
--- richer ACP ContentBlocks. cb(err, stop_reason) fires on turn end.
function Session:prompt(content_blocks, cb)
  if not self._session_id then
    if cb then
      cb({ code = -32000, message = "session not created" })
    end
    return
  end
  if self._current_turn then
    if cb then
      cb({ code = -32000, message = "turn already in flight" })
    end
    return
  end
  self._current_turn = { cb = cb }
  self._conn:request("session/prompt", {
    sessionId = self._session_id,
    prompt = content_blocks,
  }, function(result, err)
    if not self._current_turn then
      return
    end
    self._current_turn = nil
    if err then
      if cb then
        cb(err)
      end
      return
    end
    if cb then
      cb(nil, result and result.stopReason)
    end
  end)
end

--- Cancel the in-flight turn.
function Session:cancel()
  if not self._session_id or not self._conn then
    return
  end
  self._conn:notify("session/cancel", { sessionId = self._session_id })
end

function Session:state()
  return self._state
end

function Session:is_busy()
  return self._current_turn ~= nil
end

function Session:is_ready()
  return self._state == "ready" and self._session_id ~= nil
end

function Session:session_id()
  return self._session_id
end

function Session:agent_capabilities()
  return self._agent_capabilities
end

--- Close this session. For pooled sessions (`shared = true`), cancels any
--- in-flight turn, sends `session/close` if supported, and detaches from the
--- pool WITHOUT killing the shared agent process. For dedicated sessions
--- (`shared = false`), terminates the underlying process.
function Session:stop(opts)
  if self._bridge_token then
    bridge.revoke(self._bridge_token)
    self._bridge_token = nil
  end
  if self._current_turn then
    self:cancel()
    self._current_turn = nil
  end

  if self._shared then
    local sid = self._session_id
    local conn = self._conn
    if self._pool_entry then
      pool.unregister_session(self._pool_entry, sid, self)
      self._pool_entry = nil
    end
    if sid and conn and conn:is_alive() and self:_supports_session_close() then
      conn:request("session/close", { sessionId = sid }, function() end)
    end
    self._session_id = nil
    self._conn = nil
    self._state = "exited"
    return
  end

  if self._conn then
    self._conn:stop(opts)
  end
end

M.Session = Session

return M
