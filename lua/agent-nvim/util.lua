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

--- Return the agent-nvim UI role of `win` ("chat" | "input" | nil).
function M.window_role(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  local ok, role = pcall(vim.api.nvim_win_get_var, win, "agent_nvim_role")
  if ok and (role == "chat" or role == "input") then
    return role
  end
  local buf = vim.api.nvim_win_get_buf(win)
  if vim.api.nvim_buf_is_valid(buf) then
    if vim.bo[buf].filetype == "acpchat" then
      return "chat"
    end
    local name = vim.api.nvim_buf_get_name(buf)
    if name:match("^acp%-chat%-input://") then
      return "input"
    end
  end
  return nil
end

--- Tag (or clear) the UI role of `win` ("chat" | "input" | nil).
function M.set_window_role(win, role)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  if role then
    pcall(vim.api.nvim_win_set_var, win, "agent_nvim_role", role)
  else
    pcall(vim.api.nvim_win_del_var, win, "agent_nvim_role")
  end
end

--- True when `win` belongs to the chat UI (transcript or input composer) and
--- must never be repurposed by file/terminal/split tools.
function M.is_protected_window(win)
  return M.window_role(win) ~= nil
end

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
--- (normal file buffers, not terminals, chat UI, quickfix, floating popups, etc.)
function M.is_code_window(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  if M.is_protected_window(win) then
    return false
  end
  local cfg = vim.api.nvim_win_get_config(win)
  if cfg.relative and cfg.relative ~= "" then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  return M.is_code_buf(buf)
end

--- True if `win` is a main-area host window (non-floating, non-terminal,
--- non-sidebar/qf), including a window currently displaying an `acpchat` buffer.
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
  local win = vim.api.nvim_get_current_win()
  if M.is_protected_window(win) then
    return true
  end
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
--- Never returns a protected chat/composer window unless `bufnr` itself is an
--- `acpchat` buffer.
function M.find_code_window(bufnr)
  M.setup_tracking()

  local looking_for_chat = bufnr and vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].filetype == "acpchat"

  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    -- Prefer current tabpage first, then any tabpage.
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_buf(win) == bufnr and is_main_host_window(win) then
        if looking_for_chat or not M.is_protected_window(win) then
          return win, vim.api.nvim_get_current_tabpage()
        end
      end
    end
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if vim.api.nvim_win_get_buf(win) == bufnr and is_main_host_window(win) then
          if looking_for_chat or not M.is_protected_window(win) then
            return win, tab
          end
        end
      end
    end
  end

  local cur_win = vim.api.nvim_get_current_win()
  if M.is_code_window(cur_win) then
    return cur_win, vim.api.nvim_get_current_tabpage()
  end

  if state.last_code_win and M.is_code_window(state.last_code_win) then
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
--- showing a chat buffer) WITHOUT changing focus. Used only by chat UI /
--- explicit user jumps from the chat transcript.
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

  if state.last_code_win and M.is_code_window(state.last_code_win) then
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
    if vim.api.nvim_win_get_buf(win) == bufnr and not M.is_protected_window(win) then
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

--- Ensure a window suitable for code operations exists, NEVER clobbering
--- protected chat/composer windows unless `opts.allow_chat_window == true`.
---
--- opts:
---   focus (boolean, default true unless user is in a terminal/chat buffer)
---   allow_chat_window (boolean, default false)
function M.ensure_code_window(bufnr, opts)
  opts = opts or {}
  local want_focus = opts.focus
  if want_focus == nil then
    want_focus = not M.in_interactive_chat_or_term()
  end

  local win, tab
  if opts.allow_chat_window then
    win, tab = M.find_main_window(bufnr)
  else
    win, tab = M.find_code_window(bufnr)
  end

  if win then
    if want_focus then
      if tab and tab ~= vim.api.nvim_get_current_tabpage() then
        vim.api.nvim_set_current_tabpage(tab)
      end
      vim.api.nvim_set_current_win(win)
    end
    return win
  end

  -- No unprotected code window exists yet. Create a fresh code window without
  -- clobbering the chat transcript or bottom terminal composer.
  local prev_win = vim.api.nvim_get_current_win()
  local prev_tab = vim.api.nvim_get_current_tabpage()
  local cfg_ok, plugin = pcall(require, "agent-nvim")
  local dedicated_tab = cfg_ok and plugin.config and plugin.config.tools and plugin.config.tools.dedicated_tab == true

  local new_win
  if dedicated_tab then
    -- Reuse an existing non-chat tab if one already has a code window.
    for _, t in ipairs(vim.api.nvim_list_tabpages()) do
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(t)) do
        if M.is_code_window(w) then
          new_win = w
          if want_focus then
            vim.api.nvim_set_current_tabpage(t)
            vim.api.nvim_set_current_win(w)
          end
          return w
        end
      end
    end
    vim.cmd("tabnew")
    new_win = vim.api.nvim_get_current_win()
    if not want_focus and vim.api.nvim_tabpage_is_valid(prev_tab) then
      vim.api.nvim_set_current_tabpage(prev_tab)
      if vim.api.nvim_win_is_valid(prev_win) then
        vim.api.nvim_set_current_win(prev_win)
      end
    end
  else
    -- Split cleanly beside the chat transcript window (keeping the bottom
    -- terminal composer pinned across the bottom).
    local chat_win = nil
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if M.window_role(w) == "chat" then
        chat_win = w
        break
      end
    end
    if chat_win and vim.api.nvim_win_is_valid(chat_win) then
      vim.api.nvim_win_call(chat_win, function()
        vim.cmd("leftabove vsplit")
        vim.cmd("enew")
        new_win = vim.api.nvim_get_current_win()
      end)
    else
      vim.cmd("topleft split")
      vim.cmd("enew")
      new_win = vim.api.nvim_get_current_win()
    end

    if want_focus and new_win and vim.api.nvim_win_is_valid(new_win) then
      vim.api.nvim_set_current_win(new_win)
    elseif vim.api.nvim_win_is_valid(prev_win) then
      vim.api.nvim_set_current_win(prev_win)
    end
  end

  if new_win and vim.api.nvim_win_is_valid(new_win) then
    state.last_code_win = new_win
  end
  return new_win
end

--- Display `bufnr` in a code window and optionally position cursor,
--- without stealing focus from a terminal/chat window unless `opts.focus == true`.
function M.show_buffer_in_code_window(bufnr, line, col, opts)
  opts = opts or {}
  local win = M.ensure_code_window(bufnr, {
    focus = opts.focus,
    allow_chat_window = opts.allow_chat_window,
  })
  if vim.api.nvim_win_get_buf(win) ~= bufnr then
    vim.api.nvim_win_set_buf(win, bufnr)
  end
  if M.is_code_buf(bufnr) and not M.is_protected_window(win) then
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

--- Resolve the project root: LSP root_dir, then git toplevel, then cwd.
---@param bufnr integer|nil Buffer to inspect for an attached LSP client (default: current buffer)
---@return string
function M.project_root(bufnr)
  if bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local opts = bufnr and { bufnr = bufnr } or nil
  local ok, clients = pcall(vim.lsp.get_clients, opts)
  if ok and clients then
    for _, client in ipairs(clients) do
      local root = client.config and client.config.root_dir
      if type(root) == "string" and root ~= "" then
        return root
      end
    end
  end
  local ok_git, git_root = pcall(vim.fn.systemlist, { "git", "rev-parse", "--show-toplevel" })
  if ok_git and vim.v.shell_error == 0 and git_root[1] and git_root[1] ~= "" then
    return git_root[1]
  end
  return vim.fn.getcwd()
end

return M
