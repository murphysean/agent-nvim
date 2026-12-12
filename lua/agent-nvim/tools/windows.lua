local registry = require("agent-nvim.mcp.registry")
local buffer_io = require("agent-nvim.buffer_io")
local util = require("agent-nvim.util")

registry.register("window_list", {
  annotations = {
    title = "List Windows",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "List windows in the current tab in condensed 1-line format (`win ID: buf #N path:L:C (WxH)`).",
  inputSchema = {
    type = "object",
    properties = vim.empty_dict(),
  },
}, function(_)
  local wins = vim.api.nvim_tabpage_list_wins(0)
  local cur_win = vim.api.nvim_get_current_win()
  local lines = {}

  for _, win in ipairs(wins) do
    local buf = vim.api.nvim_win_get_buf(win)
    local cursor = vim.api.nvim_win_get_cursor(win)
    local width = vim.api.nvim_win_get_width(win)
    local height = vim.api.nvim_win_get_height(win)
    local name = vim.api.nvim_buf_get_name(buf)
    local rel = name ~= "" and buffer_io.rel_path(name) or "[No Name]"
    local bt = vim.bo[buf].buftype
    local ui_role = util.window_role(win)
    local role = ui_role and (" [" .. ui_role .. ", protected]") or (bt ~= "" and (" [" .. bt .. "]") or "")
    local mark = win == cur_win and "*" or ""

    table.insert(
      lines,
      string.format(
        "win %d%s: buf #%d %s:%d:%d (%dx%d)%s",
        win,
        mark,
        buf,
        rel,
        cursor[1],
        cursor[2] + 1,
        width,
        height,
        role
      )
    )
  end

  return table.concat(lines, "\n")
end)

registry.register("window_split", {
  annotations = {
    title = "Split Window",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = false,
    openWorldHint = false,
  },
  description = "Split the code window horizontally or vertically, optionally opening a file",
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

  local buf = vim.api.nvim_win_get_buf(new_win)
  return string.format("Opened %s split win %d (buf #%d)", direction, new_win, buf)
end)

registry.register("window_close", {
  annotations = {
    title = "Close Window",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Close a window by ID (defaults to active code window)",
  inputSchema = {
    type = "object",
    properties = {
      winid = {
        type = "integer",
        description = "Window ID to close. Default: active code window.",
      },
      force = {
        type = "boolean",
        description = "Allow closing protected chat/composer windows when explicitly targeted. Default false.",
      },
    },
  },
}, function(args)
  local win = args.winid or util.find_code_window()
  if not win or not vim.api.nvim_win_is_valid(win) then
    error("Target window not found")
  end
  if util.is_protected_window(win) and args.force ~= true then
    error(string.format("Window %d is a protected %s window (pass force=true to close it)", win, util.window_role(win)))
  end
  vim.api.nvim_win_close(win, false)
  return "Closed win " .. win
end)

registry.register("tab_list", {
  annotations = {
    title = "List Tabs",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "List tab pages in condensed 1-line format",
  inputSchema = {
    type = "object",
    properties = vim.empty_dict(),
  },
}, function(_)
  local tabs = vim.api.nvim_list_tabpages()
  local current_tab = vim.api.nvim_get_current_tabpage()
  local lines = {}

  for i, tab in ipairs(tabs) do
    local wins = vim.api.nvim_tabpage_list_wins(tab)
    local win = vim.api.nvim_tabpage_get_win(tab)
    local buf = vim.api.nvim_win_get_buf(win)
    local rel = buffer_io.rel_path(vim.api.nvim_buf_get_name(buf))
    local mark = tab == current_tab and "*" or ""

    table.insert(lines, string.format("tab %d%s (id=%d): %d win(s), %s", i, mark, tab, #wins, rel))
  end

  return table.concat(lines, "\n")
end)
