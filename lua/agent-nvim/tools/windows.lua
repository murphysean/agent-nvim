local registry = require("agent-nvim.mcp.registry")
local buffer_io = require("agent-nvim.buffer_io")
local util = require("agent-nvim.util")

registry.register("window_list", {
  annotations = {
    title = "List Windows",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "List all windows in the current tab with their buffer info and cursor positions",
  inputSchema = {
    type = "object",
    properties = vim.empty_dict(),
  },
}, function(_)
  local wins = vim.api.nvim_tabpage_list_wins(0)
  local result = {}

  for _, win in ipairs(wins) do
    local buf = vim.api.nvim_win_get_buf(win)
    local cursor = vim.api.nvim_win_get_cursor(win)
    local width = vim.api.nvim_win_get_width(win)
    local height = vim.api.nvim_win_get_height(win)

    table.insert(result, {
      winid = win,
      bufnr = buf,
      file = buffer_io.rel_path(vim.api.nvim_buf_get_name(buf)),
      cursor_line = cursor[1],
      cursor_col = cursor[2],
      width = width,
      height = height,
    })
  end

  return vim.json.encode(result)
end)

registry.register("window_split", {
  annotations = {
    title = "Split Window",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = false,
    openWorldHint = false,
  },
  description = "Split the current window horizontally or vertically, optionally opening a file",
  inputSchema = {
    type = "object",
    properties = {
      direction = {
        type = "string",
        enum = { "horizontal", "vertical" },
        description = "Split direction. Default horizontal.",
      },
      file = {
        type = "string",
        description = "Optional file to open in the new split",
      },
    },
  },
}, function(args)
  local prev_win = vim.api.nvim_get_current_win()
  local keep_focus = util.in_interactive_chat_or_term()
  local base_win = util.ensure_code_window(nil, { focus = true })
  local direction = args.direction or "horizontal"
  local cmd = direction == "vertical" and "vsplit" or "split"

  local new_win
  vim.api.nvim_win_call(base_win, function()
    if args.file then
      vim.cmd(cmd .. " " .. vim.fn.fnameescape(args.file))
    else
      vim.cmd(cmd)
    end
    new_win = vim.api.nvim_get_current_win()
  end)

  if keep_focus and vim.api.nvim_win_is_valid(prev_win) then
    vim.api.nvim_set_current_win(prev_win)
  end

  return vim.json.encode({
    winid = new_win,
    bufnr = vim.api.nvim_win_get_buf(new_win),
  })
end)

registry.register("window_close", {
  annotations = {
    title = "Close Window",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Close a window by ID",
  inputSchema = {
    type = "object",
    properties = {
      winid = {
        type = "integer",
        description = "Window ID to close. Default: current window.",
      },
    },
  },
}, function(args)
  local win = args.winid or util.find_code_window()
  if not win or not vim.api.nvim_win_is_valid(win) then
    error("Target window not found")
  end
  vim.api.nvim_win_close(win, false)
  return "Window closed"
end)

registry.register("tab_list", {
  annotations = {
    title = "List Tabs",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "List all tab pages with their window count and current buffer",
  inputSchema = {
    type = "object",
    properties = vim.empty_dict(),
  },
}, function(_)
  local tabs = vim.api.nvim_list_tabpages()
  local current_tab = vim.api.nvim_get_current_tabpage()
  local result = {}

  for _, tab in ipairs(tabs) do
    local wins = vim.api.nvim_tabpage_list_wins(tab)
    local win = vim.api.nvim_tabpage_get_win(tab)
    local buf = vim.api.nvim_win_get_buf(win)

    table.insert(result, {
      tabnr = tab,
      is_current = tab == current_tab,
      window_count = #wins,
      current_file = buffer_io.rel_path(vim.api.nvim_buf_get_name(buf)),
    })
  end

  return vim.json.encode(result)
end)
