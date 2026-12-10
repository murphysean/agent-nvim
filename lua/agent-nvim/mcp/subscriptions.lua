-- Modern (2026-07-28) subscription registry.
--
-- In the stateless revision there is no session and no GET stream: a client
-- opens one long-lived `subscriptions/listen` request per set of notifications
-- it cares about, and the server answers on that request's own response
-- stream. Every message on the stream carries
-- `_meta["io.modelcontextprotocol/subscriptionId"]` = the JSON-RPC id of the
-- `subscriptions/listen` request, which is how a client (and this server)
-- demultiplexes concurrent subscriptions sharing one channel.
--
-- This module owns the subscription state and the filter semantics; it knows
-- nothing about HTTP. Callers hand it a "sink":
--
--   sink.start()          switch the response into streaming mode (idempotent)
--   sink.send(payload)    deliver one JSON-RPC message, returns false if dead
--   sink.comment(text)    SSE keep-alive comment (optional)
--   sink.close()          end the stream
--   sink.is_alive()       transport still writable
--
-- Legacy sessions keep their own per-session subscriptions in sessions.lua;
-- the fan-out helpers at the bottom of this module are called from there so
-- both eras see the same editor events.

local json = require("agent-nvim.json")

local M = {}

M.ACK_METHOD = "notifications/subscriptions/acknowledged"
M.META_SUBSCRIPTION_ID = "io.modelcontextprotocol/subscriptionId"

--- Keep-alive interval. The spec recommends comment lines on long-lived
--- streams so idle subscriptions survive proxies and impatient clients.
local KEEPALIVE_MS = 30000

--- @type table<string, table>
local subscriptions = {}
local keepalive_timer = nil

local function key(id)
  return tostring(id)
end

local BOOLEAN_FIELDS = {
  "toolsListChanged",
  "promptsListChanged",
  "resourcesListChanged",
}

--- Normalize a `params.notifications` filter.
---
--- Every field is optional; omitting one means "do not send me that".
--- Returns the filter plus an error message when the client sent something
--- malformed (a string where a boolean belongs, a non-array
--- `resourceSubscriptions`, ...).
--- @param raw any
--- @return table|nil, string|nil
function M.parse_filter(raw)
  if raw == nil then
    -- Zero filters is legal: the stream carries only the acknowledgment.
    return { uris = {}, uri_list = {} }
  end
  if type(raw) ~= "table" then
    return nil, "Invalid params: notifications must be an object"
  end

  local filter = { uris = {}, uri_list = {} }

  for _, field in ipairs(BOOLEAN_FIELDS) do
    local value = raw[field]
    if value ~= nil then
      if type(value) ~= "boolean" then
        return nil, "Invalid params: notifications." .. field .. " must be a boolean"
      end
      filter[field] = value
    end
  end

  local resource_subscriptions = raw.resourceSubscriptions
  if resource_subscriptions ~= nil then
    if type(resource_subscriptions) ~= "table" then
      return nil, "Invalid params: notifications.resourceSubscriptions must be an array of URIs"
    end
    for _, uri in ipairs(resource_subscriptions) do
      if type(uri) ~= "string" then
        return nil, "Invalid params: notifications.resourceSubscriptions must contain strings"
      end
      filter.uris[uri] = true
      table.insert(filter.uri_list, uri)
    end
  end

  return filter
end

--- The subset of a requested filter this server honors, in wire form.
--- @param filter table
--- @return table
function M.honored_filter(filter)
  local honored = {}
  for _, field in ipairs(BOOLEAN_FIELDS) do
    if filter[field] then
      honored[field] = true
    end
  end
  if #filter.uri_list > 0 then
    honored.resourceSubscriptions = filter.uri_list
  end
  if next(honored) == nil then
    -- JSON object, not [] — `notifications` is always an object on the wire.
    return vim.empty_dict()
  end
  return honored
end

local function is_alive(sub)
  return sub.sink ~= nil and (sub.sink.is_alive == nil or sub.sink.is_alive())
end

local function forget(sub)
  if subscriptions[key(sub.id)] == sub then
    subscriptions[key(sub.id)] = nil
  end
end

local function send(sub, method, params)
  if not is_alive(sub) then
    forget(sub)
    return false
  end
  params = params or {}
  params._meta = params._meta or {}
  params._meta[M.META_SUBSCRIPTION_ID] = sub.id
  local payload = json.encode({
    jsonrpc = "2.0",
    method = method,
    params = params,
  })
  if sub.sink.send(payload) == false then
    forget(sub)
    return false
  end
  return true
end

M.send = send

--- Open a subscription.
---
--- Starts the stream and sends `notifications/subscriptions/acknowledged`
--- first — the spec requires the acknowledgment to precede every other
--- message belonging to this subscription id.
--- @param id any JSON-RPC id of the `subscriptions/listen` request
--- @param filter table result of parse_filter
--- @param sink table see the module comment
--- @return table subscription
function M.open(id, filter, sink)
  -- A JSON-RPC id is unique among a peer's in-flight requests, so a repeat
  -- means the client replaced (or reused) the id: drop the old stream.
  local existing = subscriptions[key(id)]
  if existing then
    forget(existing)
    if existing.sink and existing.sink.close then
      existing.sink.close()
    end
  end

  local sub = {
    id = id,
    filter = filter,
    sink = sink,
  }
  subscriptions[key(id)] = sub

  if sink.start then
    sink.start()
  end

  sink.send(json.encode({
    jsonrpc = "2.0",
    method = M.ACK_METHOD,
    params = {
      _meta = {
        [M.META_SUBSCRIPTION_ID] = id,
      },
      notifications = M.honored_filter(filter),
    },
  }))

  M.start_keepalive()
  return sub
end

--- Close a subscription.
---
--- `graceful` sends the `subscriptions/listen` completion result before
--- closing the stream, which tells the client the stream ended on purpose
--- (server shutdown) rather than by accident.
--- @param id any
--- @param graceful boolean|nil
--- @return boolean closed
function M.close(id, graceful)
  local sub = subscriptions[key(id)]
  if not sub then
    return false
  end
  forget(sub)

  if not is_alive(sub) then
    return true
  end

  if graceful then
    sub.sink.send(json.encode({
      jsonrpc = "2.0",
      id = sub.id,
      result = {
        resultType = "complete",
        _meta = {
          [M.META_SUBSCRIPTION_ID] = sub.id,
        },
      },
    }))
  end

  if sub.sink.close then
    -- Let the completion result flush before the socket goes away.
    vim.defer_fn(function()
      if sub.sink and sub.sink.close then
        sub.sink.close()
      end
    end, 20)
  end

  return true
end

--- Cancel a subscription because the client asked (notifications/cancelled).
function M.cancel(id)
  return M.close(id, false)
end

--- Send `notifications/resources/updated` to subscriptions watching `uri`.
function M.notify_resource_updated(uri)
  for _, sub in pairs(subscriptions) do
    if sub.filter.uris[uri] then
      send(sub, "notifications/resources/updated", { uri = uri })
    end
  end
end

--- Send `notifications/resources/list_changed` to subscriptions that asked
--- for the resource list.
function M.notify_resources_list_changed()
  for _, sub in pairs(subscriptions) do
    if sub.filter.resourcesListChanged then
      send(sub, "notifications/resources/list_changed", {})
    end
  end
end

--- Send `notifications/tools/list_changed` to subscriptions that asked for it.
function M.notify_tools_list_changed()
  for _, sub in pairs(subscriptions) do
    if sub.filter.toolsListChanged then
      send(sub, "notifications/tools/list_changed", {})
    end
  end
end

--- Send `notifications/prompts/list_changed` to subscriptions that asked for it.
function M.notify_prompts_list_changed()
  for _, sub in pairs(subscriptions) do
    if sub.filter.promptsListChanged then
      send(sub, "notifications/prompts/list_changed", {})
    end
  end
end

--- Gracefully end every subscription (server shutdown).
function M.shutdown()
  local ids = {}
  for _, sub in pairs(subscriptions) do
    table.insert(ids, sub.id)
  end
  for _, id in ipairs(ids) do
    M.close(id, true)
  end
end

function M.start_keepalive()
  if keepalive_timer then
    return
  end
  keepalive_timer = vim.loop.new_timer()
  if not keepalive_timer then
    return
  end
  keepalive_timer:start(
    KEEPALIVE_MS,
    KEEPALIVE_MS,
    vim.schedule_wrap(function()
      for _, sub in pairs(subscriptions) do
        if not is_alive(sub) then
          forget(sub)
        elseif sub.sink.comment then
          sub.sink.comment("keep-alive")
        end
      end
      if next(subscriptions) == nil then
        M.stop_keepalive()
      end
    end)
  )
end

function M.stop_keepalive()
  if keepalive_timer then
    keepalive_timer:stop()
    keepalive_timer:close()
    keepalive_timer = nil
  end
end

--- Number of live subscriptions.
function M.count()
  local n = 0
  for _ in pairs(subscriptions) do
    n = n + 1
  end
  return n
end

--- Snapshot for :checkhealth and debugging.
function M.list()
  local result = {}
  for _, sub in pairs(subscriptions) do
    table.insert(result, {
      id = sub.id,
      notifications = M.honored_filter(sub.filter),
    })
  end
  table.sort(result, function(a, b)
    return tostring(a.id) < tostring(b.id)
  end)
  return result
end

function M.reset()
  M.stop_keepalive()
  for _, sub in pairs(subscriptions) do
    if sub.sink and sub.sink.close then
      sub.sink.close()
    end
  end
  subscriptions = {}
end

return M
