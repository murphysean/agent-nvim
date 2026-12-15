--- In-memory review records shared by the review buffer, tours, and chat.
---
--- A record ties an exact Git scope to the generated Markdown, the buffer it
--- lives in, the ACP chat that produced it, and (once requested) its tour.

local M = {}

local records = {}
local next_id = 0

function M.create(scope, opts)
  opts = opts or {}
  next_id = next_id + 1
  local id = string.format("review-%d-%d", os.time(), next_id)
  local record = {
    id = id,
    seq = next_id,
    scope = scope,
    title = opts.title or string.format("Review: %s", scope.head_name or scope.head_ref or "HEAD"),
    created_at = os.time(),
    chat_id = opts.chat_id,
    review_markdown = nil,
    review_bufnr = nil,
    tour = nil,
    followup_offered = false,
    tour_offered = false,
  }
  records[id] = record
  return record
end

function M.get(id)
  if type(id) ~= "string" then
    return nil
  end
  return records[id]
end

function M.update(id, values)
  local record = M.get(id)
  if not record then
    return nil
  end
  for k, v in pairs(values or {}) do
    record[k] = v
  end
  return record
end

function M.for_buffer(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local id = vim.b[bufnr].agent_review_id
  return id and M.get(id) or nil
end

function M.latest()
  local latest
  for _, record in pairs(records) do
    if
      not latest
      or (record.created_at or 0) > (latest.created_at or 0)
      or ((record.created_at or 0) == (latest.created_at or 0) and (record.seq or 0) > (latest.seq or 0))
    then
      latest = record
    end
  end
  return latest
end

--- Return the current review buffer contents, falling back to the captured
--- final assistant message.
function M.review_markdown(record)
  if not record then
    return ""
  end
  local buf = record.review_bufnr
  if buf and vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end
  return record.review_markdown or ""
end

local function tour_context(tour)
  if type(tour) ~= "table" then
    return ""
  end
  local lines = {
    "## Tour",
    string.format("- Title: %s", tour.title or "Code Tour"),
  }
  if type(tour.stops) == "table" then
    table.insert(lines, string.format("- Stops: %d", #tour.stops))
    for i, stop in ipairs(tour.stops) do
      local range = stop.end_line
          and stop.end_line > stop.start_line
          and string.format("%s:%d-%d", stop.file, stop.start_line, stop.end_line)
        or string.format("%s:%d", stop.file, stop.start_line)
      table.insert(lines, string.format("  %d. %s (%s)", i, stop.title or "", range))
      if stop.narration and stop.narration ~= "" then
        table.insert(lines, "     " .. stop.narration:gsub("\n", " "))
      end
      for _, ann in ipairs(stop.annotations or {}) do
        table.insert(
          lines,
          string.format("     - [%s] line %d: %s", ann.kind or "note", ann.line or stop.start_line, ann.text or "")
        )
      end
    end
  end
  if tour.summary and tour.summary ~= "" then
    table.insert(lines, "")
    table.insert(lines, "### Tour Summary")
    table.insert(lines, tour.summary)
  end
  return table.concat(lines, "\n")
end

--- Build the context supplied to a follow-up chat.
function M.context_text(record, opts)
  opts = opts or {}
  if not record then
    return ""
  end
  local lines = {
    "# Code Review Follow-up Context",
    "",
    "Continue the existing review; do not start a new review unless asked.",
    "",
    require("agent-nvim.review_scope").prompt_context(record.scope),
  }

  local markdown = M.review_markdown(record)
  if markdown ~= "" then
    table.insert(lines, "")
    table.insert(lines, "## Review Document")
    table.insert(lines, markdown)
  end

  local tour = record.tour
  if not tour then
    local ok, tour_mod = pcall(require, "agent-nvim.tour")
    local status = ok and tour_mod.status and tour_mod.status() or nil
    if status and status.review_id == record.id then
      tour = {
        title = status.title,
        stops = status.stops,
        summary = status.summary,
      }
    end
  end
  local tour_text = tour_context(tour)
  if tour_text ~= "" then
    table.insert(lines, "")
    table.insert(lines, tour_text)
  end

  if opts.question and opts.question ~= "" then
    table.insert(lines, "")
    table.insert(lines, "## User Question")
    table.insert(lines, opts.question)
  end
  return table.concat(lines, "\n")
end

--- Initial system prompt for a brand-new follow-up chat. Existing review chats
--- already contain the review in their conversation history, so they don't
--- need this duplicated into a fresh turn.
function M.followup_system_prompt(record)
  local context = M.context_text(record)
  local ok, plugin = pcall(require, "agent-nvim")
  local cfg = ok and plugin.config or {}
  local base
  if require("agent-nvim.acp.system_prompt").resolve then
    base = require("agent-nvim.acp.system_prompt").resolve(cfg)
  end
  if base and base.text then
    return {
      mode = base.mode or "append",
      key = base.key or "agent-nvim",
      text = base.text .. "\n\n" .. context,
    }
  end
  return { mode = "append", text = context }
end

return M
