--- Shared ACP connection pool.
---
--- Multiplexes multiple independent ACP sessions (chat tabs, one-shot AI assist
--- completions/explains/fixes) onto a single long-lived agent process per
--- unique spawn configuration (`command`, `args`, `env`, `cwd`).
---
--- Benefits:
---   - Eliminates the 1-3s process cold-start on new chat tabs and inline
---     assist keymaps once the agent process is warm.
---   - Routes `session/update` notifications and `session/request_permission`
---     requests strictly by `sessionId` so concurrent sessions never bleed into
---     each other.
---   - Tears down cleanly on `VimLeavePre` via `M.shutdown_all({ sync = true })`.

local Connection = require("agent-nvim.acp.connection")

local M = {}

local PROTOCOL_VERSION = 1

-- spawn_key -> PooledEntry
local entries = {}

local function canonical_env(env)
  if type(env) ~= "table" then
    return ""
  end
  local keys = {}
  for k in pairs(env) do
    table.insert(keys, tostring(k))
  end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    table.insert(parts, k .. "=" .. tostring(env[k]))
  end
  return table.concat(parts, "\0")
end

--- Compute a deterministic pool key for a spawn configuration.
function M.key_for(spawn, cwd)
  local parts = {
    tostring(spawn.command or ""),
    table.concat(spawn.args or {}, "\0"),
    canonical_env(spawn.env),
    tostring(cwd or vim.fn.getcwd()),
  }
  return table.concat(parts, "\1")
end

local function dispatch_inbound_request(entry, method, params, respond)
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
    local sid = params and params.sessionId
    local sess = sid and entry.sessions[sid]
    if sess then
      sess:_handle_permission(params, respond)
    else
      respond({ outcome = { outcome = "selected", optionId = "reject-once" } })
    end
    return
  end
  respond({ code = -32601, message = "Method not found: " .. method }, true)
end

local function dispatch_notification(entry, method, params)
  if method == "session/update" then
    local sid = params and params.sessionId
    local sess = sid and entry.sessions[sid]
    if sess then
      sess:_handle_update(params)
    end
    return
  end
end

--- Acquire (or lazily spawn + initialize) a shared ACP connection for `opts`.
--- opts: { spawn = { command, args, env }, cwd, client_info }
--- Calls `cb(err, entry)` once initialized.
function M.acquire(opts, cb)
  assert(opts and opts.spawn and opts.spawn.command, "pool.acquire: spawn.command required")
  local cwd = opts.cwd or vim.fn.getcwd()
  local key = M.key_for(opts.spawn, cwd)
  local existing = entries[key]

  if existing and existing.conn and existing.conn:is_alive() then
    if existing.state == "ready" then
      if cb then
        cb(nil, existing)
      end
      return existing
    elseif existing.state == "connecting" then
      if cb then
        table.insert(existing.waiters, cb)
      end
      return existing
    end
  end

  local entry = {
    key = key,
    command = opts.spawn.command,
    cwd = cwd,
    conn = nil,
    state = "connecting", -- connecting | ready | dead
    waiters = cb and { cb } or {},
    sessions = {}, -- session_id -> Session
    subscribers = {}, -- Session -> true
    agent_capabilities = {},
    agent_info = {},
    init_result = nil,
  }
  entries[key] = entry

  local function flush_waiters(err)
    local list = entry.waiters
    entry.waiters = {}
    for _, waiter in ipairs(list) do
      pcall(waiter, err, err and nil or entry)
    end
  end

  entry.conn = Connection.new({
    command = opts.spawn.command,
    args = opts.spawn.args or {},
    env = opts.spawn.env or {},
    cwd = cwd,
    on_notification = function(method, params)
      dispatch_notification(entry, method, params)
    end,
    on_request = function(method, params, respond)
      dispatch_inbound_request(entry, method, params, respond)
    end,
    on_exit = function(code, signal)
      entry.state = "dead"
      if entries[key] == entry then
        entries[key] = nil
      end
      flush_waiters({ code = -32099, message = "agent exited during initialize" })
      local subs = {}
      for sess in pairs(entry.subscribers) do
        table.insert(subs, sess)
      end
      entry.subscribers = {}
      entry.sessions = {}
      for _, sess in ipairs(subs) do
        pcall(function()
          sess:_handle_exit(code, signal)
        end)
      end
    end,
    on_stderr = function(line)
      for sess in pairs(entry.subscribers) do
        if sess._opts and sess._opts.on_stderr then
          pcall(sess._opts.on_stderr, line)
        end
      end
    end,
  })

  if not entry.conn:start() then
    entry.state = "dead"
    if entries[key] == entry then
      entries[key] = nil
    end
    flush_waiters({ code = -32099, message = "spawn failed" })
    return nil
  end

  -- Do NOT advertise fs/terminal capabilities so goose doesn't inject its
  -- competing developer builtins on top of our MCP bridge.
  entry.conn:request("initialize", {
    protocolVersion = PROTOCOL_VERSION,
    clientCapabilities = {},
    clientInfo = opts.client_info or { name = "agent-nvim", version = "1.0.0" },
  }, function(result, err)
    if err then
      entry.state = "dead"
      if entries[key] == entry then
        entries[key] = nil
      end
      pcall(function()
        entry.conn:stop()
      end)
      flush_waiters(err)
      return
    end
    entry.agent_capabilities = result and result.agentCapabilities or {}
    entry.agent_info = result and result.agentInfo or {}
    entry.init_result = result
    entry.state = "ready"
    flush_waiters(nil)
  end)

  return entry
end

function M.attach_subscriber(entry, sess)
  if entry and sess then
    entry.subscribers[sess] = true
  end
end

function M.detach_subscriber(entry, sess)
  if entry and sess then
    entry.subscribers[sess] = nil
  end
end

function M.register_session(entry, session_id, sess)
  if entry and session_id and sess then
    entry.sessions[session_id] = sess
    entry.subscribers[sess] = true
  end
end

function M.unregister_session(entry, session_id, sess)
  if not entry then
    return
  end
  if session_id and entry.sessions[session_id] == sess then
    entry.sessions[session_id] = nil
  end
  if sess then
    entry.subscribers[sess] = nil
  end
end

--- Summary of active pooled connections (for `:checkhealth` and diagnostics).
function M.list()
  local out = {}
  for _, entry in pairs(entries) do
    local sess_count = 0
    for _ in pairs(entry.sessions) do
      sess_count = sess_count + 1
    end
    table.insert(out, {
      command = entry.command,
      cwd = entry.cwd,
      state = entry.state,
      alive = entry.conn ~= nil and entry.conn:is_alive(),
      sessions = sess_count,
    })
  end
  return out
end

--- Shut down all pooled ACP processes (called on `VimLeavePre`).
function M.shutdown_all(opts)
  local list = {}
  for k, entry in pairs(entries) do
    entries[k] = nil
    table.insert(list, entry)
  end
  for _, entry in ipairs(list) do
    entry.state = "dead"
    entry.sessions = {}
    entry.subscribers = {}
    if entry.conn then
      pcall(function()
        entry.conn:stop(opts)
      end)
    end
  end
end

return M
