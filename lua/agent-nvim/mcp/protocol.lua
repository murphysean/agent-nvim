local json = require("agent-nvim.json")
local sessions = require("agent-nvim.sessions")
local mrtr = require("agent-nvim.mcp.mrtr")
local plugin_version = require("agent-nvim.version")

local M = {}

--------------------------------------------------------------------------
-- Protocol revisions
--
-- MCP revisions are dated, and 2026-07-28 changes the lifecycle rather than
-- adding fields:
--
-- Legacy (initialize handshake, protocol-level sessions):
--   2025-03-26  Streamable HTTP, tools/resources/prompts, sampling.
--   2025-06-18  Structured tool output, elicitation, resource links,
--               MCP-Protocol-Version header on later requests.
--   2025-11-25  Icons, URL-mode elicitation, sampling tool calling, tasks.
--
-- Modern (stateless, per-request _meta):
--   2026-07-28  No initialize, no Mcp-Session-Id, no GET stream, no ping,
--               no resources/subscribe; server/discover is mandatory;
--               resultType on every result; ttlMs/cacheScope on cacheable
--               results; MCP-Protocol-Version/Mcp-Method/Mcp-Name headers
--               validated against the body; input_required replaces
--               server-initiated requests.
--
-- This server is dual-era: a request carrying per-request _meta is served
-- statelessly under the modern revision, and an `initialize` request selects
-- legacy semantics for that HTTP session. See the transports spec's
-- "Backward Compatibility" section.
--------------------------------------------------------------------------

--- Legacy revisions, newest first. `initialize` only ever negotiates within
--- this list: modern revisions are selected per request, never by handshake.
M.LEGACY_PROTOCOL_VERSIONS = {
  "2025-11-25",
  "2025-06-18",
  "2025-03-26",
}

M.LATEST_LEGACY_PROTOCOL_VERSION = M.LEGACY_PROTOCOL_VERSIONS[1]

--- The modern (stateless) revision implemented by this server.
M.MODERN_PROTOCOL_VERSION = "2026-07-28"

--- Newest revision the server can speak. Kept for callers that want a single
--- string; prefer supported_versions() when advertising.
M.LATEST_PROTOCOL_VERSION = M.MODERN_PROTOCOL_VERSION

-- Backwards-compatible alias: older code (and the stdio bridge test) reads
-- M.PROTOCOL_VERSION.
M.PROTOCOL_VERSION = M.LATEST_PROTOCOL_VERSION

M.SERVER_INFO = {
  name = "neovim-mcp",
  version = plugin_version,
}

-- MCP error codes (2026-07-28 reserves -32020..-32099 for the spec).
M.METHOD_NOT_FOUND = -32601
M.INVALID_PARAMS = -32602
M.HEADER_MISMATCH = -32020
M.MISSING_REQUIRED_CLIENT_CAPABILITY = -32021
M.UNSUPPORTED_PROTOCOL_VERSION = -32022

-- Pre-2026 code for "resource not found"; superseded by INVALID_PARAMS.
M.RESOURCE_NOT_FOUND_LEGACY = -32002

--- Reserved per-request `_meta` keys.
M.META_PROTOCOL_VERSION = "io.modelcontextprotocol/protocolVersion"
M.META_CLIENT_INFO = "io.modelcontextprotocol/clientInfo"
M.META_CLIENT_CAPABILITIES = "io.modelcontextprotocol/clientCapabilities"
M.META_SERVER_INFO = "io.modelcontextprotocol/serverInfo"

--- Cache hints for cacheable results (2026-07-28 requires ttlMs/cacheScope on
--- these methods). Static lists are safe to share; buffer-backed lists and
--- reads are per-editor and immediately stale.
local CACHE_POLICY = {
  ["server/discover"] = { ttlMs = 3600000, cacheScope = "public" },
  ["tools/list"] = { ttlMs = 300000, cacheScope = "public" },
  ["prompts/list"] = { ttlMs = 300000, cacheScope = "public" },
  ["resources/templates/list"] = { ttlMs = 300000, cacheScope = "public" },
  ["resources/list"] = { ttlMs = 0, cacheScope = "private" },
  ["resources/read"] = { ttlMs = 0, cacheScope = "private" },
}

--- Methods that existed in legacy revisions but are gone in 2026-07-28.
--- Serving them to a modern client would be non-conformant, so they answer
--- METHOD_NOT_FOUND (HTTP 404).
local MODERN_REMOVED_METHODS = {
  initialize = true,
  ping = true,
  ["logging/setLevel"] = true,
  ["resources/subscribe"] = true,
  ["resources/unsubscribe"] = true,
  ["notifications/initialized"] = true,
  ["notifications/roots/list_changed"] = true,
}

--- True when the stateless 2026-07-28 revision is enabled (config
--- `protocol_2026`, default true).
function M.protocol_2026_enabled()
  local ok, plugin = pcall(require, "agent-nvim")
  if not ok or type(plugin) ~= "table" or type(plugin.config) ~= "table" then
    return true
  end
  return plugin.config.protocol_2026 ~= false
end

--- All revisions the server currently advertises, newest first.
--- @return string[]
function M.supported_versions()
  local versions = {}
  if M.protocol_2026_enabled() then
    table.insert(versions, M.MODERN_PROTOCOL_VERSION)
  end
  for _, v in ipairs(M.LEGACY_PROTOCOL_VERSIONS) do
    table.insert(versions, v)
  end
  return versions
end

--- True when the given revision is served right now (honours the config gate).
--- @param proto string|nil
--- @return boolean
function M.supports_protocol_version(proto)
  if type(proto) ~= "string" then
    return false
  end
  for _, supported in ipairs(M.supported_versions()) do
    if supported == proto then
      return true
    end
  end
  return false
end

--- True when the given revision is legacy (initialize-handshake based).
--- @param proto string|nil
--- @return boolean
function M.supports_legacy_version(proto)
  if type(proto) ~= "string" then
    return false
  end
  for _, supported in ipairs(M.LEGACY_PROTOCOL_VERSIONS) do
    if supported == proto then
      return true
    end
  end
  return false
end

--- Choose the revision to answer an `initialize` request with.
---
--- Per the MCP spec the server echoes the client's requested version when it
--- implements it; otherwise it answers with its newest legacy revision and the
--- client decides whether to continue or disconnect. Modern revisions are not
--- negotiable here: they are selected per request by carrying `_meta`.
--- @param requested string|nil protocolVersion sent by the client
--- @return string
function M.negotiate_protocol_version(requested)
  if M.supports_legacy_version(requested) then
    return requested
  end
  return M.LATEST_LEGACY_PROTOCOL_VERSION
end

--- Which era a request belongs to. A dual-era server decides per request:
--- modern per-request `_meta` means stateless, otherwise legacy.
--- @param msg table decoded JSON-RPC message
--- @return "modern"|"legacy"
function M.detect_era(msg)
  if type(msg) ~= "table" then
    return "legacy"
  end
  local params = msg.params
  if type(params) ~= "table" then
    return "legacy"
  end
  local meta = params._meta
  if type(meta) == "table" and meta[M.META_PROTOCOL_VERSION] ~= nil then
    return "modern"
  end
  return "legacy"
end

--- Decode an `Mcp-Name` header value, which may use the Base64 sentinel
--- format for values that are not safe plain ASCII header text.
--- @param value string|nil
--- @return string|nil
function M.decode_header_value(value)
  if type(value) ~= "string" then
    return nil
  end
  local encoded = value:match("^=%?base64%?(.*)%?=$")
  if not encoded then
    return value
  end
  local ok, decoded = pcall(function()
    return vim.base64.decode(encoded)
  end)
  if ok and type(decoded) == "string" then
    return decoded
  end
  return value
end

--- The body field mirrored into `Mcp-Name` for a request, if any.
--- @param method string|nil
--- @param params table
--- @return string|nil
local function header_name_for(method, params)
  if method == "tools/call" or method == "prompts/get" then
    return params.name
  elseif method == "resources/read" then
    return params.uri
  end
  return nil
end

--- Validate a modern (2026-07-28) HTTP request against its headers.
---
--- Returns nil when the request is acceptable, otherwise a description the
--- caller turns into an HTTP 400 with a JSON-RPC error body.
--- @param msg table decoded JSON-RPC message
--- @param headers table lowercased HTTP headers
--- @return nil|{status:integer, code:integer, message:string, data:table|nil}
function M.validate_modern_request(msg, headers)
  headers = headers or {}
  local params = type(msg.params) == "table" and msg.params or {}
  local meta = type(params._meta) == "table" and params._meta or {}

  local body_version = meta[M.META_PROTOCOL_VERSION]
  if type(body_version) ~= "string" then
    return {
      status = 400,
      code = M.INVALID_PARAMS,
      message = "Invalid params: _meta['" .. M.META_PROTOCOL_VERSION .. "'] is required",
    }
  end

  local header_version = headers["mcp-protocol-version"]
  if header_version == nil then
    return {
      status = 400,
      code = M.HEADER_MISMATCH,
      message = "Header mismatch: MCP-Protocol-Version header is required",
    }
  end
  if header_version ~= body_version then
    return {
      status = 400,
      code = M.HEADER_MISMATCH,
      message = string.format(
        "Header mismatch: MCP-Protocol-Version header value '%s' does not match body value '%s'",
        header_version,
        body_version
      ),
    }
  end

  if not M.supports_protocol_version(body_version) then
    return {
      status = 400,
      code = M.UNSUPPORTED_PROTOCOL_VERSION,
      message = "Unsupported protocol version",
      data = {
        supported = M.supported_versions(),
        requested = body_version,
      },
    }
  end

  if type(meta[M.META_CLIENT_CAPABILITIES]) ~= "table" then
    return {
      status = 400,
      code = M.INVALID_PARAMS,
      message = "Invalid params: _meta['" .. M.META_CLIENT_CAPABILITIES .. "'] is required",
    }
  end

  local header_method = headers["mcp-method"]
  if header_method == nil then
    return {
      status = 400,
      code = M.HEADER_MISMATCH,
      message = "Header mismatch: Mcp-Method header is required",
    }
  end
  if header_method ~= msg.method then
    return {
      status = 400,
      code = M.HEADER_MISMATCH,
      message = string.format(
        "Header mismatch: Mcp-Method header value '%s' does not match body value '%s'",
        header_method,
        tostring(msg.method)
      ),
    }
  end

  local expected_name = header_name_for(msg.method, params)
  if expected_name ~= nil then
    local header_name = headers["mcp-name"]
    if header_name == nil then
      return {
        status = 400,
        code = M.HEADER_MISMATCH,
        message = string.format("Header mismatch: Mcp-Name header is required for %s", tostring(msg.method)),
      }
    end
    if M.decode_header_value(header_name) ~= expected_name then
      return {
        status = 400,
        code = M.HEADER_MISMATCH,
        message = string.format(
          "Header mismatch: Mcp-Name header value '%s' does not match body value '%s'",
          header_name,
          tostring(expected_name)
        ),
      }
    end
  end

  return nil
end

--- Server capabilities for a given era.
---
--- `resources.subscribe` means "this server can tell you when a resource you
--- care about changes". Legacy clients do that with resources/subscribe; modern
--- clients do it with `subscriptions/listen`, so the same flag is truthful for
--- both eras even though the mechanism differs.
--- @param era "modern"|"legacy"
--- @return table
function M.capabilities_for(era)
  if era == "modern" then
    return {
      tools = { listChanged = false },
      resources = { subscribe = true, listChanged = true },
      prompts = { listChanged = false },
      completions = vim.empty_dict(),
    }
  end
  return M.CAPABILITIES
end

M.CAPABILITIES = {
  tools = { listChanged = false },
  resources = { subscribe = true, listChanged = true },
  prompts = { listChanged = false },
  completions = vim.empty_dict(),
}

--- Result for `server/discover`. Required by 2026-07-28; harmless to answer
--- for any modern request.
--- @return table
local SERVER_INSTRUCTIONS = "Controls a live Neovim instance. All file/search/LSP tools prefer open Neovim buffers "
  .. "(including unsaved edits) and load unbuffered files into Neovim automatically. "
  .. "Tool outputs are condensed by default (e.g. read_file caps at 100 lines, search/list/exec outputs are bounded) "
  .. "to protect context; pass explicit start_line/end_line, limit, max_lines, or verbose=true only when needed. "
  .. "Edits to existing files via edit_file/write_file may be gated by user diff approval (config.review_edits); "
  .. "creating new files with write_file and lsp_rename apply directly."

function M.discover_result()
  return {
    resultType = "complete",
    supportedVersions = M.supported_versions(),
    capabilities = M.capabilities_for("modern"),
    _meta = {
      [M.META_SERVER_INFO] = M.SERVER_INFO,
    },
    instructions = SERVER_INSTRUCTIONS,
    ttlMs = 3600000,
    cacheScope = "public",
  }
end

--- Capabilities of the most recent *legacy* `initialize`.
---
--- 2026-07-28 clients carry capabilities per request and are never recorded
--- here: sampling, roots, and logging do not exist for them, so letting their
--- capabilities leak into this table would enable features that cannot reach
--- them.
M.client_capabilities = {}

--- True when the legacy session advertised `capability`.
function M.client_supports(capability)
  return M.client_capabilities[capability] ~= nil
end

--- Auto-subscribe a session based on read-like tool usage.
--- Maps tool calls to resource URIs the client implicitly cares about.
--- Legacy only: modern clients have no per-session subscription surface.
function M._auto_subscribe_tool(session_id, tool_name, arguments)
  if tool_name == "read_file" then
    local path = arguments.path
    if path then
      -- Resolve to absolute path
      if not path:match("^/") then
        path = vim.fn.getcwd() .. "/" .. path
      end
      sessions.subscribe(session_id, "file://" .. path)
    end
  elseif tool_name == "buffer_get_content" then
    local bufnr = arguments.buffer
    if bufnr then
      sessions.subscribe(session_id, "nvim://buffer/" .. bufnr)
    end
    if arguments.file then
      local path = arguments.file
      if not path:match("^/") then
        path = vim.fn.getcwd() .. "/" .. path
      end
      sessions.subscribe(session_id, "file://" .. path)
    end
  elseif tool_name == "buffer_open" then
    local path = arguments.file
    if path then
      if not path:match("^/") then
        path = vim.fn.getcwd() .. "/" .. path
      end
      sessions.subscribe(session_id, "file://" .. path)
    end
  elseif tool_name == "cursor_get" then
    sessions.subscribe(session_id, "nvim://cursor")
  elseif tool_name == "diagnostics" then
    sessions.subscribe(session_id, "nvim://diagnostics")
  elseif tool_name == "quickfix_get" then
    sessions.subscribe(session_id, "nvim://quickfix")
  end
end

--- Dispatch a decoded JSON-RPC message.
---
--- `ctx` describes the peer:
---   era               "legacy" | "modern"
---   session_id        legacy session id (nil for modern)
---   respond           function(body[, status]) used for async tool results
---   open_subscription function(id, filter) -> "stream"; opens a
---                     `subscriptions/listen` stream (modern, streaming transport)
---   stream_progress   function(token, message) emits a progress notification
---                     on the current request's response stream (modern)
---   method            set here, used for result decoration
---   binding           set here; what an `input_required` retry is checked
---                     against (method, target name, parameter digest)
---   input_responses   set here; the client's answers on an MRTR retry
---   input_required    set by a handler through `mrtr.request`; the request
---                     then ends with `resultType: "input_required"`
---   client_capabilities set here; this request's (modern) or this session's
---                     (legacy) client capabilities
---
--- Returns the response body (string), "async" when the tool answers later,
--- or nil for notifications. A second return value carries an HTTP status
--- when the transport requires something other than 200.
--- @param msg table
--- @param tool_registry table
--- @param ctx table|nil
--- @return string|nil, integer|nil
function M.handle(msg, tool_registry, ctx)
  ctx = ctx or {}
  ctx.era = ctx.era == "modern" and "modern" or "legacy"
  local modern = ctx.era == "modern"

  if type(msg) ~= "table" then
    return M.error_response(vim.NIL, -32700, "Parse error")
  end

  local method = msg.method
  local id = msg.id
  local params = type(msg.params) == "table" and msg.params or {}
  local meta = type(params._meta) == "table" and params._meta or {}

  ctx.method = method
  ctx.params = params

  -- What an `input_required` retry is checked against: the method, the target
  -- it was issued for, and a digest of the parameters that must not change
  -- between the interrupted request and the retry.
  ctx.binding = {
    method = method,
    name = mrtr.target_name(method, params),
    digest = mrtr.digest_for(method, params),
  }

  if modern then
    -- Capabilities ride every request and are deliberately NOT copied into
    -- `M.client_capabilities`. That global is the legacy lifecycle's view of
    -- the connected session: sampling, roots, and logging were removed for
    -- 2026-07-28 clients (SEP-2577), so a modern peer must never be able to
    -- turn on a server-initiated feature that cannot reach it.
    local caps = meta[M.META_CLIENT_CAPABILITIES]
    if type(caps) == "table" then
      ctx.client_capabilities = caps
    end
    local client_info = meta[M.META_CLIENT_INFO]
    if type(client_info) == "table" then
      ctx.client_info = client_info
    end

    -- MRTR retry: the client answers an `input_required` result by repeating
    -- the original request with `inputResponses` and the state we issued.
    -- Only requests that may be interrupted accept it; anywhere else the
    -- fields are meaningless and ignored.
    if mrtr.SUPPORTED_METHODS[method] then
      if params.inputResponses ~= nil then
        if type(params.inputResponses) ~= "table" then
          return M.error_response(id, M.INVALID_PARAMS, "Invalid params: inputResponses must be an object")
        end
        ctx.input_responses = params.inputResponses
      end
      if params.requestState ~= nil then
        local payload, state_err = mrtr.verify_state(params.requestState, ctx.binding)
        if not payload then
          -- Tampered, expired, replayed, or lifted onto another request.
          return M.error_response(id, M.INVALID_PARAMS, state_err)
        end
        ctx.request_state = payload
      end
    end
  else
    -- Legacy peers have no MRTR; server-initiated requests are their only
    -- input channel, gated by what the last `initialize` advertised.
    ctx.client_capabilities = M.client_capabilities
  end

  -- Extract Goose session ID from _meta on all incoming requests.
  -- Goose injects `agent-session-id` into request _meta for session-aware routing.
  if ctx.session_id and meta["agent-session-id"] then
    sessions.set_client_session_id(ctx.session_id, meta["agent-session-id"])
  end

  -- Handle responses to server-initiated requests (sampling, etc.)
  if not method and id and (msg.result or msg.error) then
    if not modern then
      local sampling = require("agent-nvim.mcp.sampling")
      if sampling.handle_response(msg) then
        return nil
      end
    end
    return nil
  end

  if modern then
    if method == "server/discover" then
      return M.success_response(id, M.discover_result(), ctx)
    end
    if method == "notifications/cancelled" then
      -- In 2026-07-28 cancellation is the only way a client can end a stream
      -- over a non-HTTP transport (stdio); on Streamable HTTP the client just
      -- closes the SSE stream and this never arrives.
      local request_id = params.requestId
      if request_id ~= nil then
        require("agent-nvim.mcp.subscriptions").cancel(request_id)
      end
      return nil
    end
    if method == "subscriptions/listen" then
      local subscriptions = require("agent-nvim.mcp.subscriptions")
      local filter, filter_err = subscriptions.parse_filter(params.notifications)
      if not filter then
        return M.error_response(id, M.INVALID_PARAMS, filter_err), 400
      end
      if id == nil then
        return M.error_response(vim.NIL, M.INVALID_PARAMS, "Invalid params: subscriptions/listen is a request")
      end
      if ctx.open_subscription == nil then
        -- No streaming transport (e.g. a one-shot caller): the method cannot
        -- be served rather than silently answered with a result that would
        -- tell the client its subscription is already over.
        return M.error_response(id, M.METHOD_NOT_FOUND, "Method not found: subscriptions/listen requires a stream"), 404
      end
      return ctx.open_subscription(id, filter)
    end
    if MODERN_REMOVED_METHODS[method] then
      -- Notifications get no answer; requests get METHOD_NOT_FOUND.
      if id == nil then
        return nil
      end
      return M.error_response(
        id,
        M.METHOD_NOT_FOUND,
        "Method not found: " .. method .. " (removed in " .. M.MODERN_PROTOCOL_VERSION .. ")"
      ),
        404
    end
  else
    if method == "initialize" then
      local roots_module = require("agent-nvim.mcp.roots")
      if params.roots then
        roots_module.set(params.roots)
      end
      if params.capabilities then
        M.client_capabilities = params.capabilities
      end

      -- Notify lifecycle that a capable client may have connected
      vim.schedule(function()
        local lifecycle = require("agent-nvim.sampling_lifecycle")
        lifecycle.on_session_ready()
      end)

      return M.success_response(id, {
        protocolVersion = M.negotiate_protocol_version(params.protocolVersion),
        capabilities = M.CAPABILITIES,
        serverInfo = M.SERVER_INFO,
        instructions = SERVER_INSTRUCTIONS,
      })
    end

    if method == "notifications/initialized" then
      return nil
    end

    if method == "notifications/roots/list_changed" then
      local roots_module = require("agent-nvim.mcp.roots")
      if params.roots then
        roots_module.set(params.roots)
      end
      return nil
    end

    if method == "ping" then
      return M.success_response(id, vim.empty_dict())
    end
  end

  -- Tools
  if method == "tools/list" then
    local tools = tool_registry.list_tools()
    return M.success_response(id, {
      tools = tools,
    }, ctx)
  end

  if method == "tools/call" then
    local tool_name = params.name
    local arguments = params.arguments or {}

    if type(tool_name) ~= "string" then
      return M.error_response(id, M.INVALID_PARAMS, "Invalid params: missing tool name")
    end

    -- Extract progressToken from _meta if provided by client. In the modern
    -- era progress rides this request's own response stream; legacy sessions
    -- have the session-level SSE stream instead.
    local progress_token = meta.progressToken or nil
    local progress_fn = nil
    if progress_token ~= nil then
      if modern and ctx.stream_progress then
        progress_fn = function(message)
          ctx.stream_progress(progress_token, message)
        end
      elseif ctx.session_id then
        local progress_count = 0
        progress_fn = function(message)
          progress_count = progress_count + 1
          sessions.send_notification(ctx.session_id, "notifications/progress", {
            progressToken = progress_token,
            progress = progress_count,
            message = message,
          })
        end
      end
    end

    local responded = false
    local function respond_with(ok, content, is_error)
      if responded then
        return
      end
      responded = true
      local response_body
      if not ok then
        response_body = M.error_response(id, M.INVALID_PARAMS, content)
      else
        local call_result = { content = content }
        if is_error then
          call_result.isError = true
        end
        response_body = M.success_response(id, call_result, ctx)
      end
      -- Auto-subscribe after successful read-like tool calls (legacy only).
      if ok and ctx.session_id then
        M._auto_subscribe_tool(ctx.session_id, tool_name, arguments)
      end
      if ctx.respond then
        ctx.respond(response_body)
      end
    end

    local result = tool_registry.call_tool(tool_name, arguments, respond_with, progress_fn, ctx)

    -- A handler that needs something only the client can provide (a user
    -- decision, a model call) answers with `input_required` instead of
    -- finishing: the call ends here and the client retries with the answers.
    if ctx.input_required then
      responded = true
      return M.input_required_response(id, ctx.input_required.requests, ctx.input_required.state, ctx)
    end

    if result == "async" then
      return "async"
    end
    return nil
  end

  -- Resources
  if method == "resources/list" then
    local resource_registry = require("agent-nvim.mcp.resources")
    local resources = resource_registry.list()
    return M.success_response(id, { resources = resources }, ctx)
  end

  if method == "resources/read" then
    local resource_registry = require("agent-nvim.mcp.resources")
    local uri = params.uri
    if not uri then
      return M.error_response(id, M.INVALID_PARAMS, "Missing uri parameter")
    end
    local ok, contents = resource_registry.read(uri)
    if not ok then
      return M.error_response(id, modern and M.INVALID_PARAMS or M.RESOURCE_NOT_FOUND_LEGACY, contents)
    end
    -- Auto-subscribe: reading a resource implies interest in updates
    -- (legacy only; modern clients use subscriptions/listen).
    if ctx.session_id then
      sessions.subscribe(ctx.session_id, uri)
    end
    return M.success_response(id, { contents = contents }, ctx)
  end

  if method == "resources/templates/list" then
    local resource_registry = require("agent-nvim.mcp.resources")
    local templates = resource_registry.list_templates()
    return M.success_response(id, { resourceTemplates = templates }, ctx)
  end

  if method == "resources/subscribe" then
    local uri = params.uri
    if uri and ctx.session_id then
      sessions.subscribe(ctx.session_id, uri)
    end
    return M.success_response(id, vim.empty_dict(), ctx)
  end

  if method == "resources/unsubscribe" then
    local uri = params.uri
    if uri and ctx.session_id then
      sessions.unsubscribe(ctx.session_id, uri)
    end
    return M.success_response(id, vim.empty_dict(), ctx)
  end

  -- Completion
  if method == "completion/complete" then
    local completion = require("agent-nvim.mcp.completion")
    local ref = params.ref
    local argument = params.argument
    if not ref or not argument then
      return M.error_response(id, M.INVALID_PARAMS, "Missing ref or argument parameter")
    end
    local result = completion.complete(ref, argument)
    return M.success_response(id, { completion = result }, ctx)
  end

  -- Prompts
  if method == "prompts/list" then
    local prompt_registry = require("agent-nvim.mcp.prompts")
    local prompt_list = prompt_registry.list()
    return M.success_response(id, { prompts = prompt_list }, ctx)
  end

  if method == "prompts/get" then
    local prompt_registry = require("agent-nvim.mcp.prompts")
    local name = params.name
    if not name then
      return M.error_response(id, M.INVALID_PARAMS, "Missing name parameter")
    end
    local ok, result = prompt_registry.get(name, params.arguments)
    if not ok then
      return M.error_response(id, modern and M.INVALID_PARAMS or M.RESOURCE_NOT_FOUND_LEGACY, result)
    end
    return M.success_response(id, result, ctx)
  end

  return M.error_response(id, M.METHOD_NOT_FOUND, "Method not found: " .. (method or "nil")), modern and 404 or nil
end

--- Legacy entrypoint: decode a raw body and dispatch under legacy semantics.
--- Kept so the stdio bridge and older callers keep working unchanged.
--- @param request_body string
--- @param tool_registry table
--- @param session_id string|nil
--- @param respond_fn function|nil
--- @return string|nil
function M.handle_jsonrpc(request_body, tool_registry, session_id, respond_fn)
  local msg = json.decode(request_body)
  if not msg then
    return M.error_response(nil, -32700, "Parse error")
  end
  return (
    M.handle(msg, tool_registry, {
      era = "legacy",
      session_id = session_id,
      respond = respond_fn,
    })
  )
end

--- Build an `input_required` result (Multi Round-Trip Requests).
---
--- The request that needed more information ends here; the client retries the
--- same call with `inputResponses` plus the `requestState` echoed verbatim.
--- Interim results are never cacheable, so the caching hints that
--- `success_response` adds for cacheable methods are deliberately absent.
--- @param id any
--- @param input_requests table|nil map of key -> { method = string, params = table }
--- @param request_state string|nil opaque, signed binding of the request
--- @param ctx table|nil
--- @return string
function M.input_required_response(id, input_requests, request_state, ctx)
  local result = { resultType = "input_required" }
  if input_requests ~= nil and next(input_requests) ~= nil then
    result.inputRequests = input_requests
  end
  if request_state ~= nil then
    result.requestState = request_state
  end
  if ctx and ctx.era == "modern" then
    result._meta = { [M.META_SERVER_INFO] = M.SERVER_INFO }
  end
  return json.encode({
    jsonrpc = "2.0",
    id = id,
    result = result,
  })
end

--- Build a successful JSON-RPC response.
---
--- In the modern era every result carries `resultType` and server identity in
--- `_meta`, and cacheable methods carry `ttlMs`/`cacheScope`.
--- @param id any
--- @param result table
--- @param ctx table|nil
--- @return string
function M.success_response(id, result, ctx)
  if ctx and ctx.era == "modern" then
    result.resultType = "complete"
    result._meta = result._meta or {}
    result._meta[M.META_SERVER_INFO] = M.SERVER_INFO

    local policy = CACHE_POLICY[ctx.method]
    if policy then
      if result.ttlMs == nil then
        result.ttlMs = policy.ttlMs
      end
      if result.cacheScope == nil then
        result.cacheScope = policy.cacheScope
      end
    end
  end

  return json.encode({
    jsonrpc = "2.0",
    id = id,
    result = result,
  })
end

--- Build a JSON-RPC error response.
--- @param id any
--- @param code integer
--- @param message string
--- @param data any|nil extra `error.data` payload
--- @return string
function M.error_response(id, code, message, data)
  local err = {
    code = code,
    message = message,
  }
  if data ~= nil then
    err.data = data
  end

  return json.encode({
    jsonrpc = "2.0",
    id = id,
    error = err,
  })
end

return M
