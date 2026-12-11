local M = {}

local SIDEBAR_FILETYPES = {
  NvimTree = true,
  ["neo-tree"] = true,
  oil = true,
  aerial = true,
  Outline = true,
  trouble = true,
  qf = true,
  help = true,
  undotree = true,
  diff = true,
}

local state = {
  tracking_setup = false,
  last_code_win = nil,
  last_code_buf = nil,
}

--- True when `buf` is a normal file/code buffer (not terminal, chat, tree, qf, etc.).
function M.is_code_buf(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local bt = vim.api.nvim_get_option_value("buftype", { buf = buf })
  if bt ~= "" and bt ~= "acwrite" then
    return false
  end
  local ft = vim.api.nvim_get_option_value("filetype", { buf = buf })
  if SIDEBAR_FILETYPES[ft] or ft == "acpchat" then
    return false
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name:match("^acp%-") then
    return false
  end
  return true
end

--- Returns true if a window is suitable for code editing operations
--- (normal file buffers, not terminals, quickfix, floating popups, etc.)
function M.is_code_window(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  -- Floating windows are popups (cheatsheets, hover, completion, etc.)
  local cfg = vim.api.nvim_win_get_config(win)
  if cfg.relative and cfg.relative ~= "" then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  return M.is_code_buf(buf)
end

--- True if `win` is a main-area host window (non-floating, non-terminal,
--- non-sidebar/qf), such as a window currently displaying an `acpchat` buffer
--- in the main buffer area.
local function is_main_host_window(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local cfg = vim.api.nvim_win_get_config(win)
  if cfg.relative and cfg.relative ~= "" then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local bt = vim.api.nvim_get_option_value("buftype", { buf = buf })
  if bt == "terminal" or bt == "quickfix" or bt == "prompt" then
    return false
  end
  local ft = vim.api.nvim_get_option_value("filetype", { buf = buf })
  if SIDEBAR_FILETYPES[ft] then
    return false
  end
  return true
end

--- True when the user's cursor is currently inside a terminal or chat buffer,
--- where background tool calls must NOT steal window/mode focus.
function M.in_interactive_chat_or_term()
  local buf = vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local bt = vim.api.nvim_get_option_value("buftype", { buf = buf })
  if bt == "terminal" then
    return true
  end
  local ft = vim.api.nvim_get_option_value("filetype", { buf = buf })
  if ft == "acpchat" then
    return true
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name:match("^acp%-") then
    return true
  end
  return false
end

local function record_current()
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_get_current_buf()
  if M.is_code_window(win) then
    state.last_code_win = win
    state.last_code_buf = buf
  elseif M.is_code_buf(buf) then
    state.last_code_buf = buf
  end
end

--- Install autocmds to remember the most recent code window and code buffer
--- before the user focuses the chat transcript or terminal composer.
function M.setup_tracking()
  if state.tracking_setup then
    return
  end
  state.tracking_setup = true
  record_current()
  local group = vim.api.nvim_create_augroup("agent_nvim_code_tracking", { clear = true })
  vim.api.nvim_create_autocmd({ "WinEnter", "BufEnter", "WinLeave" }, {
    group = group,
    callback = record_current,
  })
end

--- Find an existing code window WITHOUT changing current window focus.
--- Returns winid (or nil if no code window is open).
function M.find_code_window(bufnr)
  M.setup_tracking()

  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    -- Prefer current tabpage first, then any tabpage.
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_buf(win) == bufnr and is_main_host_window(win) then
        return win, vim.api.nvim_get_current_tabpage()
      end
    end
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if vim.api.nvim_win_get_buf(win) == bufnr and is_main_host_window(win) then
          return win, tab
        end
      end
    end
  end

  local cur_win = vim.api.nvim_get_current_win()
  if M.is_code_window(cur_win) then
    return cur_win, vim.api.nvim_get_current_tabpage()
  end

  if state.last_code_win and M.is_code_window(state.last_code_win) then
    -- Check if still in current tabpage.
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if win == state.last_code_win then
        return win, vim.api.nvim_get_current_tabpage()
      end
    end
  end

  local best_win, best_area = nil, 0
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if M.is_code_window(win) then
      local area = vim.api.nvim_win_get_width(win) * vim.api.nvim_win_get_height(win)
      if area > best_area then
        best_win = win
        best_area = area
      end
    end
  end
  if best_win then
    return best_win, vim.api.nvim_get_current_tabpage()
  end

  return nil, nil
end

--- Find the best main-area window (code window, or main window currently
--- showing a chat buffer) WITHOUT changing focus.
function M.find_main_window(bufnr)
  local win, tab = M.find_code_window(bufnr)
  if win then
    return win, tab
  end
  local best_win, best_area = nil, 0
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if is_main_host_window(w) then
      local area = vim.api.nvim_win_get_width(w) * vim.api.nvim_win_get_height(w)
      if area > best_area then
        best_win = w
        best_area = area
      end
    end
  end
  return best_win, best_win and vim.api.nvim_get_current_tabpage() or nil
end

--- Resolve the active/most-recent code buffer WITHOUT changing window focus.
--- Falls back to the current buffer only when no code buffer exists at all.
function M.code_buf()
  M.setup_tracking()

  local cur = vim.api.nvim_get_current_buf()
  if M.is_code_buf(cur) then
    return cur
  end

  if state.last_code_win and vim.api.nvim_win_is_valid(state.last_code_win) then
    local wbuf = vim.api.nvim_win_get_buf(state.last_code_win)
    if M.is_code_buf(wbuf) then
      return wbuf
    end
  end

  if state.last_code_buf and M.is_code_buf(state.last_code_buf) then
    return state.last_code_buf
  end

  local win = M.find_code_window()
  if win then
    return vim.api.nvim_win_get_buf(win)
  end

  -- Fall back to any loaded listed code buffer.
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if M.is_code_buf(b) and vim.api.nvim_buf_is_loaded(b) and vim.bo[b].buflisted then
      return b
    end
  end
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if M.is_code_buf(b) and vim.api.nvim_buf_is_loaded(b) then
      return b
    end
  end

  return cur
end

--- Return (bufnr, line_1idx, col_0idx, winid_or_nil) for the target code buffer
--- without changing focus.
function M.code_cursor(bufnr)
  bufnr = bufnr or M.code_buf()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(win) == bufnr then
      local cur = vim.api.nvim_win_get_cursor(win)
      return bufnr, cur[1], cur[2], win
    end
  end
  if vim.api.nvim_buf_is_valid(bufnr) then
    local mark = vim.api.nvim_buf_get_mark(bufnr, '"')
    if mark and mark[1] and mark[1] > 0 then
      local total = vim.api.nvim_buf_is_loaded(bufnr) and vim.api.nvim_buf_line_count(bufnr) or mark[1]
      return bufnr, math.min(mark[1], math.max(1, total)), mark[2] or 0, nil
    end
  end
  return bufnr, 1, 0, nil
end

--- Ensure a window suitable for code operations exists.
--- opts:
---   focus (boolean, default true unless user is in a terminal buffer and
---          opts.focus is nil): whether to switch current window focus to it.
function M.ensure_code_window(bufnr, opts)
  opts = opts or {}
  local want_focus = opts.focus
  if want_focus == nil then
    -- Preserve terminal focus during background tool runs unless explicitly
    -- asked to focus (e.g. interactive diff review).
    local cur_bt = vim.bo[vim.api.nvim_get_current_buf()].buftype
    want_focus = (cur_bt ~= "terminal")
  end

  local win, tab = M.find_main_window(bufnr)
  if win then
    if want_focus then
      if tab and tab ~= vim.api.nvim_get_current_tabpage() then
        vim.api.nvim_set_current_tabpage(tab)
      end
      vim.api.nvim_set_current_win(win)
    end
    return win
  end

  -- No suitable main window exists — create a split above any bottom terminal.
  local prev_win = vim.api.nvim_get_current_win()
  vim.cmd("topleft split")
  vim.cmd("enew")
  local new_win = vim.api.nvim_get_current_win()
  state.last_code_win = new_win
  if not want_focus and vim.api.nvim_win_is_valid(prev_win) then
    vim.api.nvim_set_current_win(prev_win)
  end
  return new_win
end

--- Display `bufnr` in a code/main window and optionally position cursor,
--- without stealing focus from a terminal composer unless `opts.focus == true`.
function M.show_buffer_in_code_window(bufnr, line, col, opts)
  opts = opts or {}
  local win = M.ensure_code_window(bufnr, { focus = opts.focus })
  if vim.api.nvim_win_get_buf(win) ~= bufnr then
    vim.api.nvim_win_set_buf(win, bufnr)
  end
  if M.is_code_buf(bufnr) then
    state.last_code_win = win
    state.last_code_buf = bufnr
  end
  if line then
    local total = math.max(1, vim.api.nvim_buf_line_count(bufnr))
    local clamped_line = math.max(1, math.min(line, total))
    local line_text = vim.api.nvim_buf_get_lines(bufnr, clamped_line - 1, clamped_line, false)[1] or ""
    local clamped_col = math.max(0, math.min(col or 0, #line_text))
    pcall(vim.api.nvim_win_set_cursor, win, { clamped_line, clamped_col })
  end
  return win
end

return M
