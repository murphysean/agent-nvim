local registry = require("agent-nvim.mcp.registry")
local buffer_io = require("agent-nvim.buffer_io")
local util = require("agent-nvim.util")
local format = require("agent-nvim.tools.format")

registry.register("quickfix_set", {
  annotations = {
    title = "Set Quickfix List",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Set the quickfix list with a set of locations. Useful for presenting search results, errors, or any list of file positions the user should visit.",
  inputSchema = {
    type = "object",
    properties = {
      items = {
        type = "array",
        description = "List of quickfix entries",
        items = {
          type = "object",
          properties = {
            file = { type = "string", description = "File path" },
            line = { type = "integer", description = "Line number (1-indexed)" },
            column = { type = "integer", description = "Column (1-indexed)" },
            text = { type = "string", description = "Description text" },
            type = { type = "string", description = "Type: 'E' (error), 'W' (warning), 'I' (info)" },
          },
          required = { "file", "line", "text" },
        },
      },
      title = {
        type = "string",
        description = "Title for the quickfix list",
      },
      open = {
        type = "boolean",
        description = "Open the quickfix window after setting. Default true.",
      },
    },
    required = { "items" },
  },
}, function(args)
  local qf_items = {}
  for _, item in ipairs(args.items) do
    table.insert(qf_items, {
      filename = item.file,
      lnum = item.line,
      col = item.column or 1,
      text = item.text,
      type = item.type or "",
    })
  end

  vim.fn.setqflist({}, "r", {
    title = args.title or "MCP Results",
    items = qf_items,
  })

  if args.open ~= false then
    local prev_win = vim.api.nvim_get_current_win()
    local keep_focus = util.in_interactive_chat_or_term()
    vim.cmd("copen")
    if keep_focus and vim.api.nvim_win_is_valid(prev_win) then
      vim.api.nvim_set_current_win(prev_win)
    end
  end

  return string.format("Quickfix list set (%d items)", #qf_items)
end)

registry.register("quickfix_get", {
  annotations = {
    title = "Get Quickfix List",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get quickfix list entries in condensed `path:line:col: text` form, capped at `search_limit` by default.",
  inputSchema = {
    type = "object",
    properties = {
      offset = {
        type = "integer",
        description = "1-indexed start entry offset. Default: 1.",
      },
      limit = {
        type = "integer",
        description = "Maximum entries to return. Default: config.tools.search_limit (50).",
      },
      verbose = {
        type = "boolean",
        description = "Return all entries without clipping text. Default false.",
      },
    },
  },
}, function(args)
  local qf = vim.fn.getqflist({ all = true })
  local raw_items = qf.items or {}
  if #raw_items == 0 then
    return "Quickfix list is empty"
  end

  local verbose = args.verbose == true
  local start_idx = math.max(1, args.offset or 1)
  local lines = {}

  for i = start_idx, #raw_items do
    local item = raw_items[i]
    local file = ""
    if item.bufnr and item.bufnr > 0 and vim.api.nvim_buf_is_valid(item.bufnr) then
      file = buffer_io.rel_path(vim.api.nvim_buf_get_name(item.bufnr))
    end
    local typ = (item.type and item.type ~= "") and ("[" .. item.type .. "] ") or ""
    local body = verbose and (item.text or "") or format.clip_line(vim.trim(item.text or ""), nil, false)
    table.insert(lines, string.format("%d. %s:%d:%d: %s%s", i, file, item.lnum or 0, item.col or 1, typ, body))
  end

  local header = string.format('Quickfix "%s" (%d items):', qf.title or "", #raw_items)
  return format.join_capped(lines, {
    header = header,
    limit = args.limit,
    default_limit = format.cfg().search_limit,
    verbose = verbose,
    hint = "pass offset/limit or verbose=true",
  })
end)

registry.register("loclist_set", {
  annotations = {
    title = "Set Location List",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Set the location list for the active code window",
  inputSchema = {
    type = "object",
    properties = {
      items = {
        type = "array",
        description = "List of location entries",
        items = {
          type = "object",
          properties = {
            file = { type = "string", description = "File path" },
            line = { type = "integer", description = "Line number (1-indexed)" },
            column = { type = "integer", description = "Column (1-indexed)" },
            text = { type = "string", description = "Description text" },
          },
          required = { "file", "line", "text" },
        },
      },
      title = {
        type = "string",
        description = "Title for the location list",
      },
      open = {
        type = "boolean",
        description = "Open the location list window after setting. Default true.",
      },
    },
    required = { "items" },
  },
}, function(args)
  local loc_items = {}
  for _, item in ipairs(args.items) do
    table.insert(loc_items, {
      filename = item.file,
      lnum = item.line,
      col = item.column or 1,
      text = item.text,
    })
  end

  local target_win = util.find_code_window() or 0
  vim.fn.setloclist(target_win, {}, "r", {
    title = args.title or "MCP Locations",
    items = loc_items,
  })

  if args.open ~= false then
    local prev_win = vim.api.nvim_get_current_win()
    local keep_focus = util.in_interactive_chat_or_term()
    if target_win ~= 0 and vim.api.nvim_win_is_valid(target_win) then
      vim.api.nvim_win_call(target_win, function()
        vim.cmd("lopen")
      end)
    else
      vim.cmd("lopen")
    end
    if keep_focus and vim.api.nvim_win_is_valid(prev_win) then
      vim.api.nvim_set_current_win(prev_win)
    end
  end

  return string.format("Location list set (%d items)", #loc_items)
end)
