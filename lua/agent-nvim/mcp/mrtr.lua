--- Multi Round-Trip Requests (MCP 2026-07-28).
---
--- In the stateless revision the server can no longer *push* a request at the
--- client (that is what `sampling/createMessage`, `roots/list` and
--- `elicitation/create` used to be). Instead, when a request needs more
--- information the server answers it with `resultType: "input_required"`:
---
---   result = {
---     resultType   = "input_required",
---     inputRequests = { <server-chosen key> = { method = ..., params = ... } },
---     requestState  = "<opaque string>",
---   }
---
--- The client gathers the answers and retries the original request with
--- `inputResponses` (same keys) plus the `requestState` echoed verbatim. The
--- server then completes the call without having kept any state in between.
---
--- This module owns the pieces that must not be re-invented per call site:
---
---   * which request types the peer actually declared (`client_supports`),
---   * the `requestState` envelope: integrity, expiry, request binding and
---     single use (`encode_state` / `verify_state`),
---   * the binding digest that stops state from being replayed on a different
---     request (`digest_for`).
---
--- `requestState` is attacker-controlled input: it round-trips through the
--- client, so it is signed with a per-process key and rejected when the
--- signature, the originating method, the target name, the salient parameters
--- or the TTL do not check out. The key is never persisted: state from a
--- previous Neovim process is invalid by construction, which is exactly right
--- for a stateless protocol served by one ephemeral server.

local M = {}

--- Request types a server may place in `inputRequests`.
M.SAMPLING = "sampling/createMessage"
M.ELICITATION = "elicitation/create"
M.ROOTS = "roots/list"

--- Method name -> the client capability that must be declared for it.
local CAPABILITY_FOR_METHOD = {
  [M.SAMPLING] = "sampling",
  [M.ELICITATION] = "elicitation",
  [M.ROOTS] = "roots",
}

--- How long an `input_required` result stays answerable. Long enough for a
--- human to read a form, short enough that a stale blob cannot be replayed
--- hours later.
M.STATE_TTL_MS = 15 * 60 * 1000

--- Client requests that may be answered with `InputRequiredResult`
--- (2026-07-28 "Supported Requests"). Any other method must not carry it.
M.SUPPORTED_METHODS = {
  ["tools/call"] = true,
  ["prompts/get"] = true,
  ["resources/read"] = true,
}

local STATE_PREFIX = "mrtr1"

--- Per-process signing key, created on first use.
local signing_key = nil

--- Nonce -> expiry, for single-use enforcement.
local used_nonces = {}

local function now_ms()
  local uv = vim.uv or vim.loop
  return uv.now()
end

local function process_key()
  if signing_key then
    return signing_key
  end
  local uv = vim.uv or vim.loop
  local bytes = uv.random(32) or tostring(os.time()) .. tostring(math.random(1, 2 ^ 30))
  signing_key = vim.fn.sha256(bytes)
  return signing_key
end

--- Deterministic JSON serialisation (object keys sorted) used for digests.
--- `vim.json.encode` does not promise key order, and the retry arrives as a
--- freshly decoded table, so a stable rendering is required for the digest to
--- match across requests.
--- @param value any
--- @return string
local function canonical(value)
  local kind = type(value)
  if kind ~= "table" then
    if value == nil or value == vim.NIL then
      return "null"
    end
    return vim.json.encode(value)
  end

  local keys = {}
  for key in pairs(value) do
    keys[#keys + 1] = key
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)

  local parts = {}
  for _, key in ipairs(keys) do
    local item = value[key]
    if item ~= nil then
      parts[#parts + 1] = vim.json.encode(tostring(key)) .. ":" .. canonical(item)
    end
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

--- Drop expired nonces so the single-use table cannot grow without bound.
local function sweep(now)
  for nonce, expiry in pairs(used_nonces) do
    if expiry < now then
      used_nonces[nonce] = nil
    end
  end
end

--- The client-visible name of a request target, used for the binding and for
--- `Mcp-Name` style identification: tool name, prompt name, resource URI.
--- @param method string|nil
--- @param params table|nil
--- @return string|nil
function M.target_name(method, params)
  params = type(params) == "table" and params or {}
  if method == "tools/call" or method == "prompts/get" then
    return params.name
  elseif method == "resources/read" then
    return params.uri
  end
  return nil
end

--- Digest of the parameters that must not change between the initial request
--- and the retry (arguments / URI). Anything else the client may vary freely.
--- @param method string|nil
--- @param params table|nil
--- @return string
function M.digest_for(method, params)
  params = type(params) == "table" and params or {}
  local salient
  if method == "tools/call" or method == "prompts/get" then
    salient = params.arguments or {}
  elseif method == "resources/read" then
    salient = { uri = params.uri }
  else
    salient = {}
  end
  return vim.fn.sha256(canonical(salient))
end

--- True when the peer declared `kind` ("sampling" | "elicitation" | "roots").
---
--- For a modern client this is the per-request `_meta.clientCapabilities` of
--- *this* request; for a legacy one it is the most recent `initialize`.
--- @param ctx table|nil
--- @param kind string capability name
--- @return boolean
function M.client_supports(ctx, kind)
  local caps = ctx and ctx.client_capabilities
  if type(caps) ~= "table" then
    return false
  end
  local value = caps[kind]
  return value ~= nil and value ~= vim.NIL
end

--- True when the peer can answer the given request type.
--- @param ctx table|nil
--- @param method string
--- @return boolean
function M.supports_method(ctx, method)
  local capability = CAPABILITY_FOR_METHOD[method]
  if not capability then
    return false
  end
  return M.client_supports(ctx, capability)
end

--- Wrap `requestState` around the binding of the request being answered.
--- @param opts { method:string, name:string|nil, digest:string|nil, key:string, ttl_ms:integer|nil }
--- @return string
function M.encode_state(opts)
  local ttl = opts.ttl_ms or M.STATE_TTL_MS
  local uv = vim.uv or vim.loop
  local nonce_bytes = uv.random(12) or tostring(now_ms())
  local payload = {
    k = opts.key,
    m = opts.method,
    n = opts.name,
    d = opts.digest,
    x = now_ms() + ttl,
    u = vim.fn.sha256(nonce_bytes):sub(1, 16),
  }
  local body = vim.json.encode(payload)
  local signature = vim.fn.sha256(process_key() .. "." .. body)
  return STATE_PREFIX .. "." .. signature .. "." .. body
end

--- Verify and consume a `requestState` blob.
---
--- Returns the decoded payload, or nil plus a message explaining which check
--- failed (the caller turns that into `INVALID_PARAMS`). A payload is consumed
--- on success, so replaying the same blob fails.
--- @param state any the value the client echoed back
--- @param opts { method:string, name:string|nil, digest:string|nil }
--- @return table|nil, string|nil
function M.verify_state(state, opts)
  if type(state) ~= "string" then
    return nil, "Invalid params: requestState must be a string"
  end

  local signature, body = state:match("^" .. STATE_PREFIX .. "%.(%x+)%.(.+)$")
  if not signature then
    return nil, "Invalid params: requestState is not a recognisable state blob"
  end
  if signature ~= vim.fn.sha256(process_key() .. "." .. body) then
    return nil, "Invalid params: requestState failed integrity verification"
  end

  local ok, payload = pcall(vim.json.decode, body)
  if not ok or type(payload) ~= "table" then
    return nil, "Invalid params: requestState payload is malformed"
  end

  if payload.m ~= opts.method then
    return nil,
      string.format(
        "Invalid params: requestState was issued for %s but is presented on %s",
        tostring(payload.m),
        tostring(opts.method)
      )
  end

  local payload_name = payload.n
  if payload_name == vim.NIL then
    payload_name = nil
  end
  if payload_name ~= opts.name then
    return nil, "Invalid params: requestState was issued for a different request target"
  end

  if opts.digest ~= nil then
    local payload_digest = payload.d
    if payload_digest == vim.NIL then
      payload_digest = nil
    end
    if payload_digest ~= opts.digest then
      return nil, "Invalid params: requestState does not match these request parameters"
    end
  end

  local now = now_ms()
  if type(payload.x) ~= "number" or payload.x < now then
    return nil, "Invalid params: requestState has expired"
  end

  if payload.u ~= nil and payload.u ~= vim.NIL then
    if used_nonces[payload.u] then
      return nil, "Invalid params: requestState has already been used"
    end
    used_nonces[payload.u] = payload.x
  end
  sweep(now)

  return payload
end

--- Ask the client for input as part of the request being handled.
---
--- Modern peers answer through MRTR: the current request ends with
--- `resultType: "input_required"` and the client retries with
--- `inputResponses` + `requestState`. Legacy peers have no such mechanism
--- (server-initiated requests are the only way to reach them), so this reports
--- `false` and the caller keeps whatever local behaviour it has.
---
--- Request types the peer did not declare are dropped: the spec forbids
--- sending an `inputRequests` entry the client cannot answer. If that leaves
--- nothing to ask, the call is not interruptible and `false` is returned.
---
--- @param ctx table request context from `protocol.handle`
--- @param requests table map of key -> { method = string, params = table }
--- @param opts table|nil { ttl_ms = integer } override the state lifetime
--- @return boolean requested
function M.request(ctx, requests, opts)
  if type(ctx) ~= "table" or ctx.era ~= "modern" then
    return false
  end

  local supported = {}
  local first_key = nil
  local count = 0
  local keys = vim.tbl_keys(requests)
  table.sort(keys)
  for _, key in ipairs(keys) do
    local request = requests[key]
    if type(request) ~= "table" or type(request.method) ~= "string" then
      error("mrtr.request: every entry needs a method")
    end
    if M.supports_method(ctx, request.method) then
      supported[key] = { method = request.method, params = request.params or vim.empty_dict() }
      first_key = first_key or key
      count = count + 1
    end
  end

  if count == 0 or first_key == nil then
    return false
  end

  local binding = ctx.binding or { method = ctx.method }
  ctx.input_required = {
    requests = supported,
    state = M.encode_state({
      key = first_key,
      method = binding.method,
      name = binding.name,
      digest = binding.digest,
      ttl_ms = type(opts) == "table" and opts.ttl_ms or nil,
    }),
  }
  return true
end

--- The client's answer for `key`, or nil when the retry did not carry one.
--- @param ctx table|nil
--- @param key string
--- @return table|nil
function M.response(ctx, key)
  local responses = ctx and ctx.input_responses
  if type(responses) ~= "table" then
    return nil
  end
  local value = responses[key]
  if value == nil or value == vim.NIL then
    return nil
  end
  return value
end

--- Forget the signing key and outstanding nonces (tests, and on server stop).
function M.reset()
  signing_key = nil
  used_nonces = {}
end

return M
