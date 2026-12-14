local http = require("agent-nvim.http")
local json = require("agent-nvim.json")
local protocol = require("agent-nvim.mcp.protocol")
local registry = require("agent-nvim.mcp.registry")
local subscriptions = require("agent-nvim.mcp.subscriptions")
local sessions = require("agent-nvim.sessions")
local events = require("agent-nvim.events")
local lockfile = require("agent-nvim.lockfile")

local M = {}

local server_handle = nil
local bound_port = nil
local bound_host = nil
local auth_token = nil

--- An Origin header is only acceptable when it names this machine. Absent
--- Origin means a non-browser client (curl, SDK) and is allowed. This guards
--- against DNS-rebinding: a hostile page always carries an Origin.
local function is_origin_allowed(request)
  local origin = request and request.headers and request.headers["origin"] or ""
  if origin == "" then
    return true
  end
  return origin:find("^https?://localhost[:/]") ~= nil or origin:find("^https?://127%.0%.0%.1[:/]") ~= nil
end

local function get_cors_headers(request)
  local origin = request and request.headers and request.headers["origin"] or ""
  local allowed = is_origin_allowed(request)

  return {
    ["Access-Control-Allow-Origin"] = allowed and (origin ~= "" and origin or "http://localhost") or "http://localhost",
    ["Access-Control-Allow-Methods"] = "POST, GET, DELETE, OPTIONS",
    -- 2026-07-28 mirrors request metadata into headers; legacy clients use
    -- Mcp-Session-Id. Both must survive preflight.
    ["Access-Control-Allow-Headers"] = "Authorization, Content-Type, Mcp-Session-Id, MCP-Protocol-Version, Mcp-Method, Mcp-Name",
    ["Access-Control-Expose-Headers"] = "Mcp-Session-Id",
    ["Vary"] = "Origin",
  }
end

local function constant_time_eq(a, b)
  if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then
    return false
  end
  local diff = 0
  for i = 1, #a do
    diff = bit.bor(diff, bit.bxor(a:byte(i), b:byte(i)))
  end
  return diff == 0
end

local function is_authorized(request)
  if not auth_token or auth_token == "" then
    return true
  end
  local header = request and request.headers and request.headers["authorization"] or ""
  local provided = header:match("^[Bb][Ee][Aa][Rr][Ee][Rr]%s+(.+)$")
  if not provided then
    return false
  end
  return constant_time_eq(vim.trim(provided), auth_token)
end

local function merge_headers(base, extra)
  local merged = {}
  for k, v in pairs(base) do
    merged[k] = v
  end
  for k, v in pairs(extra or {}) do
    merged[k] = v
  end
  return merged
end

local function handle_request(request, conn)
  local cors = get_cors_headers(request)

  if not is_origin_allowed(request) then
    conn:respond(
      403,
      merge_headers(cors, { ["Content-Type"] = "application/json" }),
      json.encode({
        jsonrpc = "2.0",
        error = { code = -32600, message = "Forbidden: invalid Origin header" },
      })
    )
    return
  end

  if request.method == "OPTIONS" then
    conn:respond(204, cors, "")
    return
  end

  if request.path ~= "/mcp" then
    conn:respond(
      404,
      merge_headers(cors, {
        ["Content-Type"] = "application/json",
      }),
      json.encode({ error = "Not found" })
    )
    return
  end

  if not is_authorized(request) then
    conn:respond(
      401,
      merge_headers(cors, {
        ["Content-Type"] = "application/json",
        ["WWW-Authenticate"] = "Bearer",
      }),
      json.encode({
        jsonrpc = "2.0",
        error = { code = -32001, message = "Unauthorized: missing or invalid Bearer token" },
      })
    )
    return
  end

  -- GET /mcp — open an SSE stream for server-initiated notifications
  if request.method == "GET" then
    local accept = request.headers["accept"] or ""
    if not accept:find("text/event%-stream") then
      conn:respond(
        405,
        merge_headers(cors, {
          ["Content-Type"] = "application/json",
        }),
        json.encode({ error = "GET requires Accept: text/event-stream" })
      )
      return
    end

    local session_id = request.headers["mcp-session-id"]
    local session

    if session_id then
      -- Client claims an existing session — validate it.
      session = sessions.get(session_id)
      if not session then
        conn:respond(
          404,
          merge_headers(cors, { ["Content-Type"] = "application/json" }),
          json.encode({ error = "Session not found — please re-initialize" })
        )
        return
      end
      -- Attach (or re-attach) the SSE connection to the existing session.
      sessions.attach_connection(session_id, conn)
    else
      -- No session header — create a fresh session with the SSE connection.
      -- This supports clients that open SSE before or without POST initialize.
      session = sessions.create(conn)
    end

    conn:start_sse(merge_headers(cors, {
      ["Mcp-Session-Id"] = session.id,
    }))
    return
  end

  -- DELETE /mcp — terminate session
  if request.method == "DELETE" then
    local session_id = request.headers["mcp-session-id"]
    if not session_id or not sessions.get(session_id) then
      conn:respond(
        404,
        merge_headers(cors, { ["Content-Type"] = "application/json" }),
        json.encode({ error = "Session not found" })
      )
      return
    end
    sessions.remove(session_id)
    conn:respond(
      200,
      merge_headers(cors, {
        ["Content-Type"] = "application/json",
      }),
      json.encode({ message = "Session terminated" })
    )
    return
  end

  if request.method ~= "POST" then
    conn:respond(
      405,
      merge_headers(cors, {
        ["Content-Type"] = "application/json",
      }),
      json.encode({ error = "Method not allowed" })
    )
    return
  end

  -- POST /mcp — JSON-RPC request
  --
  -- Dual-era server: a request carrying modern per-request `_meta` is served
  -- statelessly under 2026-07-28 (no session, no Mcp-Session-Id), anything
  -- else uses the legacy initialize/session model. See
  -- mcp/protocol.lua#detect_era.
  local msg = json.decode(request.body)
  local modern = msg ~= nil and protocol.detect_era(msg) == "modern"

  if modern then
    local invalid = protocol.validate_modern_request(msg, request.headers)
    if invalid then
      conn:respond(
        invalid.status,
        merge_headers(cors, { ["Content-Type"] = "application/json" }),
        protocol.error_response((msg and msg.id) or vim.NIL, invalid.code, invalid.message, invalid.data)
      )
      return
    end

    -- 2026-07-28 answers a request on its own response stream when the client
    -- wants progress or opens a subscription, so the response shape is decided
    -- lazily: JSON by default, SSE once something needs to be streamed.
    local stream_started = false

    local function ensure_stream()
      if stream_started then
        return
      end
      stream_started = true
      conn:start_sse(merge_headers(cors, {
        -- Proxies that buffer responses would hold every notification back.
        ["X-Accel-Buffering"] = "no",
      }))
    end

    local function send_modern(response_body, status)
      if not conn:is_alive() then
        return
      end
      if stream_started then
        conn:send_sse_event("message", response_body)
        conn:close()
        return
      end
      conn:respond(
        status or 200,
        merge_headers(cors, {
          ["Content-Type"] = "application/json",
        }),
        response_body
      )
    end

    local sink = {
      start = ensure_stream,
      send = function(payload)
        if not conn:is_alive() then
          return false
        end
        ensure_stream()
        conn:send_sse_event("message", payload)
        return true
      end,
      comment = function(text)
        conn:send_sse_comment(text)
      end,
      close = function()
        conn:close()
      end,
      is_alive = function()
        return conn:is_alive()
      end,
    }

    local progress_count = 0

    local ctx = {
      era = "modern",
      respond = send_modern,
      protocol_version = msg.params._meta[protocol.META_PROTOCOL_VERSION],
      open_subscription = function(id, filter)
        subscriptions.open(id, filter, sink)
        -- The stream stays open: there is no body to return.
        return "stream"
      end,
      stream_progress = function(token, message)
        progress_count = progress_count + 1
        ensure_stream()
        conn:send_sse_event(
          "message",
          json.encode({
            jsonrpc = "2.0",
            method = "notifications/progress",
            params = {
              progressToken = token,
              progress = progress_count,
              message = message,
            },
          })
        )
      end,
    }

    local response_body, status = protocol.handle(msg, registry, ctx)

    if response_body == "stream" or response_body == "async" then
      return
    end

    if not response_body then
      if stream_started then
        conn:close()
      else
        conn:respond(202, cors, "")
      end
      return
    end

    send_modern(response_body, status)
    return
  end

  local session_id = request.headers["mcp-session-id"]

  if session_id then
    -- Client claims an existing session — validate it.
    if not sessions.get(session_id) then
      conn:respond(
        404,
        merge_headers(cors, { ["Content-Type"] = "application/json" }),
        json.encode({ error = "Session not found — please re-initialize" })
      )
      return
    end
  else
    -- First request (initialize) — generate the session ID and register it.
    -- The SSE connection will be attached later via GET.
    local bytes = vim.loop.random(16) or string.rep("\0", 16)
    session_id = bytes:gsub(".", function(c)
      return string.format("%02x", c:byte())
    end)
    sessions.create(nil, session_id)
  end

  local function send_response(response_body, status)
    if not conn:is_alive() then
      return
    end
    local headers = merge_headers(cors, {
      ["Content-Type"] = "application/json",
      ["Mcp-Session-Id"] = session_id,
    })
    conn:respond(status or 200, headers, response_body)
  end

  local ctx = {
    era = "legacy",
    session_id = session_id,
    respond = send_response,
  }

  local response_body, status = protocol.handle(msg, registry, ctx)

  if response_body == "async" then
    return
  end

  if not response_body then
    conn:respond(202, cors, "")
    return
  end

  send_response(response_body, status)
end

function M.start(host, port)
  if server_handle then
    vim.notify("MCP server already running", vim.log.levels.WARN)
    return
  end

  require("agent-nvim.tools").register_all()
  require("agent-nvim.resources").register_all()
  require("agent-nvim.prompts").register_all()

  local completion = require("agent-nvim.mcp.completion")
  completion.reset()
  completion.register_defaults()

  events.setup()
  sessions.start_ping()

  -- Reap lockfiles from crashed peers before binding.
  pcall(lockfile.gc_stale)

  local version = require("agent-nvim").version or "unknown"
  server_handle = http.create_server(host, port, handle_request)
  if not server_handle then
    return
  end

  -- When port == 0, the kernel picks a free port. Read it back.
  local sockname = server_handle:getsockname()
  bound_host = host
  bound_port = (sockname and sockname.port) or port

  local url = string.format("http://%s:%d/mcp", bound_host, bound_port)
  auth_token = lockfile.write({ url = url })

  vim.notify(string.format("MCP v%s started on %s", version, url), vim.log.levels.INFO)
end

function M.stop()
  if server_handle then
    events.teardown()
    sessions.shutdown()
    subscriptions.shutdown()
    sessions.reset()
    -- Give the graceful subscription completion frames a moment to flush
    -- before the sockets are torn down.
    vim.defer_fn(function()
      subscriptions.reset()
    end, 100)
    pcall(function()
      require("agent-nvim.bridge").revoke_all()
    end)
    server_handle:close()
    server_handle = nil
    bound_port = nil
    bound_host = nil
    auth_token = nil
    pcall(lockfile.remove)
    vim.notify("MCP server stopped", vim.log.levels.INFO)
  end
end

function M.is_running()
  return server_handle ~= nil
end

--- Returns the bound URL, or nil if the server isn't running.
function M.url()
  if not bound_host or not bound_port then
    return nil
  end
  return string.format("http://%s:%d/mcp", bound_host, bound_port)
end

--- Returns the bound port (kernel-allocated when configured port was 0), or nil.
function M.port()
  return bound_port
end

--- Returns the auth token written into the lockfile, or nil.
function M.auth_token()
  return auth_token
end

return M
