--- Bottom terminal composer window for ACP chat.
---
--- Leverages the existing workspace layout:
---   - When NvChad (`nvchad.term`) is available, reuses an open bottom
---     horizontal terminal split or opens NvChad's standard bottom terminal
---     slot (`pos = "bo sp"`) hosting the chat composer terminal buffer.
---   - Otherwise opens a clean `botright` horizontal split at the bottom.
---
--- Powered by Neovim's built-in virtual terminal (`nvim_open_term`), so the
--- input window is a genuine terminal buffer (`buftype == "terminal"`, `-- TERMINAL --`
--- mode, zero interference from code completion/autopairs/undo) with zero child
--- process overhead and instant live prompt badges:
---   - `Enter`      -> Send prompt (or Queue follow-up while LLM is responding)
---   - `Ctrl-G`     -> Steer immediately (interrupts active turn & steers agent)
---   - `Ctrl-J` / `Alt-Enter` / trailing `\` + `Enter` / multi-line paste
---                  -> Insert literal newline into multiline prompt
---   - `Up` / `Down`-> Recall prompt history
---   - `Ctrl-C`     -> Clear draft if non-empty, else cancel in-flight turn
---   - Slash commands: `/steer`, `/queue`, `/cancel`, `/pop`, `/resume`,
---                     `/clear-queue`, `/new`, `/next`, `/prev`, `/thinking`, `/help`

local sessions = require("agent-nvim.chat.sessions")

local M = {}

local ANSI = {
  reset = "\27[0m",
  bold_cyan = "\27[1;36m",
  bold_yellow = "\27[1;33m",
  bold_green = "\27[1;32m",
  dim = "\27[2m",
  clear_line = "\r\27[2K",
}

local composer = {
  buf = nil,
  chan = nil,
  win = nil,
  -- Per-chat draft buffers: chat_id -> { text = string, cursor = int }
  drafts = {},
  history = {},
  hist_idx = nil,
  saved_draft = nil,
  in_bracketed_paste = false,
  paste_buf = "",
  esc_buf = nil,
  last_badge_sig = nil,
}

local function has_nvchad_term()
  local ok, term = pcall(require, "nvchad.term")
  if ok then
    return term
  end
  return nil
end

local function current_draft()
  local active = sessions.active()
  local key = active and active.id or "_default"
  if not composer.drafts[key] then
    composer.drafts[key] = { text = "", cursor = 0 }
  end
  return composer.drafts[key]
end

local function term_write(str)
  if composer.chan and composer.chan > 0 and composer.buf and vim.api.nvim_buf_is_valid(composer.buf) then
    pcall(vim.api.nvim_chan_send, composer.chan, str)
  end
end

local function build_prompt()
  local chat = sessions.active()
  if not chat then
    return ANSI.bold_cyan .. "[acp-chat]" .. ANSI.reset .. " > ", "[acp-chat] > "
  end
  local sess = chat.session
  local state = sess and sess:state() or "idle"
  local busy = sess and sess:is_busy() or false
  local qcount = chat.pending_queue and #chat.pending_queue or 0
  local paused = chat.queue_paused

  local plain_parts = { "chat " .. chat.id }
  local color = ANSI.bold_cyan
  if busy then
    color = ANSI.bold_yellow
    table.insert(plain_parts, "streaming")
  elseif state ~= "ready" then
    color = ANSI.dim
    table.insert(plain_parts, state)
  else
    color = ANSI.bold_green
  end

  if qcount > 0 then
    table.insert(plain_parts, string.format("%d queued%s", qcount, paused and " paused" or ""))
  end

  local tag = "[" .. table.concat(plain_parts, " · ") .. "]"
  local hint = ""
  local hint_plain = ""
  if busy then
    hint = ANSI.dim .. " (Enter:queue ^G:steer ^C:stop)" .. ANSI.reset
    hint_plain = " (Enter:queue ^G:steer ^C:stop)"
  end

  return color .. tag .. ANSI.reset .. hint .. " > ", tag .. hint_plain .. " > "
end

--- Redraw the active editing line(s) in the terminal composer.
function M.redraw()
  if not composer.chan or composer.chan <= 0 then
    return
  end
  local draft = current_draft()
  local ansi_prompt, plain_prompt = build_prompt()
  local lines = vim.split(draft.text, "\n", { plain = true })

  if #lines <= 1 then
    local line = lines[1] or ""
    local out = ANSI.clear_line .. ansi_prompt .. line
    local back = #line - draft.cursor
    if back > 0 then
      out = out .. string.format("\27[%dD", back)
    end
    term_write(out)
  else
    -- For multiline drafts, render the currently edited final line cleanly with
    -- a line-count indicator so terminal cursor movement stays single-row crisp.
    local cur_line_idx = 1
    local pos = 0
    local col_in_line = draft.cursor
    for i, l in ipairs(lines) do
      if draft.cursor <= pos + #l then
        cur_line_idx = i
        col_in_line = draft.cursor - pos
        break
      end
      pos = pos + #l + 1
    end
    local active_line = lines[cur_line_idx] or ""
    local ml_tag = string.format("%s[L%d/%d]%s ", ANSI.dim, cur_line_idx, #lines, ANSI.reset)
    local out = ANSI.clear_line .. ansi_prompt .. ml_tag .. active_line
    local back = #active_line - col_in_line
    if back > 0 then
      out = out .. string.format("\27[%dD", back)
    end
    term_write(out)
  end
  composer.last_badge_sig = plain_prompt
end

local function echo_notice(msg)
  term_write(ANSI.clear_line .. ANSI.dim .. "  " .. msg .. ANSI.reset .. "\r\n")
  M.redraw()
end

local function insert_text(str)
  if str == "" then
    return
  end
  local draft = current_draft()
  local before = draft.text:sub(1, draft.cursor)
  local after = draft.text:sub(draft.cursor + 1)
  draft.text = before .. str .. after
  draft.cursor = draft.cursor + #str
  M.redraw()
end

local function prev_utf8_boundary(s, idx)
  if idx <= 0 then
    return 0
  end
  local i = idx
  while i > 1 do
    local b = s:byte(i)
    -- UTF-8 continuation bytes are 10xxxxxx (0x80..0xBF)
    if not b or b < 0x80 or b >= 0xC0 then
      return i - 1
    end
    i = i - 1
  end
  return 0
end

local function next_utf8_boundary(s, idx)
  local len = #s
  if idx >= len then
    return len
  end
  local i = idx + 2
  while i <= len do
    local b = s:byte(i)
    if not b or b < 0x80 or b >= 0xC0 then
      return i - 1
    end
    i = i + 1
  end
  return len
end

local function handle_slash_command(text)
  local chat_mod = require("agent-nvim.chat")
  local ui = require("agent-nvim.chat.ui")
  local active = sessions.active()

  local cmd, rest = text:match("^/(%S+)%s*(.*)$")
  if not cmd then
    return false
  end
  cmd = cmd:lower()
  rest = vim.trim(rest or "")

  if cmd == "steer" or cmd == "s" then
    if rest == "" then
      echo_notice("usage: /steer <message> (or press Ctrl-G after typing)")
    else
      local tag = (active and active.session and active.session:is_busy()) and "steering ↻" or "sent"
      term_write(
        ANSI.clear_line
          .. ANSI.bold_yellow
          .. "  ["
          .. tag
          .. "] "
          .. ANSI.reset
          .. (rest:gsub("\n", " ↵ "))
          .. "\r\n"
      )
      chat_mod.steer(rest)
      M.redraw()
    end
    return true
  elseif cmd == "queue" or cmd == "q" then
    if rest == "" then
      echo_notice("usage: /queue <message>")
    else
      chat_mod.send(rest, { steer = false })
      echo_notice("queued: " .. (rest:gsub("\n", " ↵ ")))
    end
    return true
  elseif cmd == "cancel" or cmd == "stop" then
    chat_mod.cancel()
    echo_notice("cancelled in-flight turn")
    return true
  elseif cmd == "pop" then
    local popped = chat_mod.pop_queue()
    if popped then
      local draft = current_draft()
      draft.text = popped
      draft.cursor = #popped
      echo_notice("popped queued prompt into editor")
    else
      echo_notice("queue is empty")
    end
    return true
  elseif cmd == "resume" then
    chat_mod.resume_queue()
    echo_notice("resumed prompt queue")
    return true
  elseif cmd == "clear-queue" or cmd == "clearq" then
    local n = chat_mod.clear_queue()
    echo_notice(string.format("cleared %d queued prompt(s)", n))
    return true
  elseif cmd == "new" then
    chat_mod.new()
    echo_notice("started new chat session #" .. tostring(sessions.active() and sessions.active().id or "?"))
    return true
  elseif cmd == "next" then
    chat_mod.next()
    M.redraw()
    return true
  elseif cmd == "prev" then
    chat_mod.prev()
    M.redraw()
    return true
  elseif cmd == "thinking" then
    if active then
      active.opts = active.opts or {}
      local cur = ui.opts(active).show_thinking == true
      active.opts.show_thinking = not cur
      echo_notice("show_thinking = " .. tostring(active.opts.show_thinking))
    end
    return true
  elseif cmd == "help" or cmd == "h" or cmd == "?" then
    term_write(
      ANSI.clear_line
        .. ANSI.dim
        .. "  Enter: send/queue · Ctrl-G: steer now · Ctrl-J / \\+Enter: newline · Ctrl-C: clear/cancel\r\n"
        .. "  /steer <msg> · /pop · /resume · /clear-queue · /cancel · /new · /next · /prev · /thinking"
        .. ANSI.reset
        .. "\r\n"
    )
    M.redraw()
    return true
  end

  return false
end

local function submit_draft(opts)
  opts = opts or {}
  local draft = current_draft()
  local text = vim.trim(draft.text)
  if text == "" then
    return
  end

  -- Save in history and reset draft BEFORE dispatching so composer stays clear.
  if composer.history[#composer.history] ~= text then
    table.insert(composer.history, text)
  end
  composer.hist_idx = nil
  composer.saved_draft = nil
  draft.text = ""
  draft.cursor = 0

  if not opts.steer and text:sub(1, 1) == "/" and handle_slash_command(text) then
    return
  end

  local chat_mod = require("agent-nvim.chat")
  local active = sessions.active()
  local busy = active and active.session and active.session:is_busy()
  local badge, badge_hl
  if opts.steer and busy then
    badge = "steer ↻"
    badge_hl = ANSI.bold_yellow
  elseif busy then
    local qn = (active.pending_queue and #active.pending_queue or 0) + 1
    badge = string.format("queued #%d", qn)
    badge_hl = ANSI.bold_yellow
  else
    badge = "sent"
    badge_hl = ANSI.bold_cyan
  end

  local one_line = text:gsub("\n", " ↵ ")
  if #one_line > 96 then
    one_line = one_line:sub(1, 96) .. "…"
  end
  term_write(ANSI.clear_line .. "  " .. badge_hl .. "[" .. badge .. "]" .. ANSI.reset .. " " .. one_line .. "\r\n")

  if opts.steer then
    chat_mod.steer(text)
  else
    chat_mod.send(text, { steer = false })
  end
  M.redraw()
end

local function history_prev()
  if #composer.history == 0 then
    return
  end
  local draft = current_draft()
  if not composer.hist_idx then
    composer.saved_draft = draft.text
    composer.hist_idx = #composer.history
  elseif composer.hist_idx > 1 then
    composer.hist_idx = composer.hist_idx - 1
  end
  draft.text = composer.history[composer.hist_idx] or ""
  draft.cursor = #draft.text
  M.redraw()
end

local function history_next()
  if not composer.hist_idx then
    return
  end
  local draft = current_draft()
  if composer.hist_idx < #composer.history then
    composer.hist_idx = composer.hist_idx + 1
    draft.text = composer.history[composer.hist_idx] or ""
  else
    composer.hist_idx = nil
    draft.text = composer.saved_draft or ""
    composer.saved_draft = nil
  end
  draft.cursor = #draft.text
  M.redraw()
end

local function process_key_stream(data)
  if not data or data == "" then
    return
  end

  -- Fast path: multi-line paste containing embedded newlines without ESC (e.g. `nvim_paste` / `p`).
  -- A single line ending with `\r` (fast typing + Enter) is NOT a multiline paste and falls through
  -- so `\r` submits normally.
  local trimmed_paste = data:gsub("\r?\n$", ""):gsub("\r$", "")
  if
    not composer.in_bracketed_paste
    and #data > 1
    and not data:find("\27", 1, true)
    and trimmed_paste:find("[\r\n]")
  then
    local normalized = trimmed_paste:gsub("\r\n", "\n"):gsub("\r", "\n")
    insert_text(normalized)
    return
  end

  local i = 1
  local n = #data
  while i <= n do
    if composer.in_bracketed_paste then
      local end_s, end_e = data:find("\27%[201~", i)
      if end_s then
        composer.paste_buf = composer.paste_buf .. data:sub(i, end_s - 1)
        local normalized = composer.paste_buf:gsub("\r\n", "\n"):gsub("\r", "\n")
        composer.paste_buf = ""
        composer.in_bracketed_paste = false
        insert_text(normalized)
        i = end_e + 1
      else
        composer.paste_buf = composer.paste_buf .. data:sub(i)
        return
      end
    elseif data:sub(i, i + 5) == "\27[200~" then
      composer.in_bracketed_paste = true
      composer.paste_buf = ""
      i = i + 6
    elseif data:byte(i) == 27 then
      -- Escape sequence
      if data:sub(i, i + 1) == "\27\r" or data:sub(i, i + 1) == "\27\n" then
        insert_text("\n")
        i = i + 2
      elseif data:sub(i, i + 2) == "\27[A" then
        history_prev()
        i = i + 3
      elseif data:sub(i, i + 2) == "\27[B" then
        history_next()
        i = i + 3
      elseif data:sub(i, i + 2) == "\27[D" then
        local draft = current_draft()
        draft.cursor = prev_utf8_boundary(draft.text, draft.cursor)
        M.redraw()
        i = i + 3
      elseif data:sub(i, i + 2) == "\27[C" then
        local draft = current_draft()
        draft.cursor = next_utf8_boundary(draft.text, draft.cursor)
        M.redraw()
        i = i + 3
      elseif data:sub(i, i + 2) == "\27[H" or data:sub(i, i + 3) == "\27[1~" then
        local draft = current_draft()
        draft.cursor = 0
        M.redraw()
        i = i + (data:sub(i, i + 2) == "\27[H" and 3 or 4)
      elseif data:sub(i, i + 2) == "\27[F" or data:sub(i, i + 3) == "\27[4~" then
        local draft = current_draft()
        draft.cursor = #draft.text
        M.redraw()
        i = i + (data:sub(i, i + 2) == "\27[F" and 3 or 4)
      elseif data:sub(i, i + 3) == "\27[3~" then
        local draft = current_draft()
        if draft.cursor < #draft.text then
          local nxt = next_utf8_boundary(draft.text, draft.cursor)
          draft.text = draft.text:sub(1, draft.cursor) .. draft.text:sub(nxt + 1)
          M.redraw()
        end
        i = i + 4
      else
        -- Skip unknown CSI sequence `\27[...X`
        local _, csi_end = data:find("^\27%[[%d;]*[%a~]", i)
        i = (csi_end or i) + 1
      end
    else
      local b = data:byte(i)
      local draft = current_draft()
      if b == 13 then -- \r (Enter)
        -- Trailing backslash continues onto a new line.
        if draft.cursor > 0 and draft.text:sub(draft.cursor, draft.cursor) == "\\" then
          draft.text = draft.text:sub(1, draft.cursor - 1) .. "\n" .. draft.text:sub(draft.cursor + 1)
          M.redraw()
        else
          submit_draft({ steer = false })
        end
        i = i + 1
      elseif b == 10 then -- \n (Ctrl-J -> literal newline)
        insert_text("\n")
        i = i + 1
      elseif b == 7 then -- \a (Ctrl-G -> Steer immediately!)
        submit_draft({ steer = true })
        i = i + 1
      elseif b == 3 then -- Ctrl-C -> clear draft if non-empty, else cancel turn
        if draft.text ~= "" then
          draft.text = ""
          draft.cursor = 0
          M.redraw()
        else
          require("agent-nvim.chat").cancel()
          echo_notice("cancelled in-flight turn")
        end
        i = i + 1
      elseif b == 127 or b == 8 then -- Backspace / Ctrl-H
        if draft.cursor > 0 then
          local prev = prev_utf8_boundary(draft.text, draft.cursor)
          draft.text = draft.text:sub(1, prev) .. draft.text:sub(draft.cursor + 1)
          draft.cursor = prev
          M.redraw()
        end
        i = i + 1
      elseif b == 21 then -- Ctrl-U (kill before cursor)
        draft.text = draft.text:sub(draft.cursor + 1)
        draft.cursor = 0
        M.redraw()
        i = i + 1
      elseif b == 11 then -- Ctrl-K (kill after cursor)
        draft.text = draft.text:sub(1, draft.cursor)
        M.redraw()
        i = i + 1
      elseif b == 23 then -- Ctrl-W (delete previous word)
        if draft.cursor > 0 then
          local prefix = draft.text:sub(1, draft.cursor)
          local stripped = prefix:gsub("%s+$", ""):gsub("%S+$", "")
          draft.text = stripped .. draft.text:sub(draft.cursor + 1)
          draft.cursor = #stripped
          M.redraw()
        end
        i = i + 1
      elseif b == 1 then -- Ctrl-A (beginning of line)
        draft.cursor = 0
        M.redraw()
        i = i + 1
      elseif b == 5 then -- Ctrl-E (end of line)
        draft.cursor = #draft.text
        M.redraw()
        i = i + 1
      elseif b == 12 then -- Ctrl-L (clear terminal scrollback & redraw)
        term_write("\27[2J\27[H")
        M.redraw()
        i = i + 1
      elseif b >= 32 then
        -- Collect contiguous printable UTF-8 bytes in one redraw pass.
        local start_i = i
        while i <= n and data:byte(i) >= 32 and data:byte(i) ~= 127 do
          i = i + 1
        end
        insert_text(data:sub(start_i, i - 1))
      else
        i = i + 1
      end
    end
  end
end

local function setup_composer_keymaps(buf)
  -- Seamless window navigation directly from Terminal mode (`<C-w>k`, etc.)
  for _, dir in ipairs({ "h", "j", "k", "l", "w", "p" }) do
    vim.keymap.set("t", "<C-w>" .. dir, "<C-\\><C-n><C-w>" .. dir, {
      buffer = buf,
      silent = true,
      desc = "acp-chat-input: window " .. dir,
    })
  end
  vim.keymap.set("n", "q", function()
    require("agent-nvim.chat.ui").hide()
  end, { buffer = buf, silent = true, desc = "acp-chat-input: hide chat" })
end

local function ensure_composer_buffer()
  if composer.buf and vim.api.nvim_buf_is_valid(composer.buf) then
    return composer.buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_buf_set_name, buf, "acp-chat-input://composer")
  vim.bo[buf].buflisted = false
  vim.bo[buf].swapfile = false
  vim.b[buf].completion = false
  vim.b[buf].cmp_enabled = false
  setup_composer_keymaps(buf)
  composer.buf = buf
  composer.chan = nil
  return buf
end

local function attach_virtual_term(buf)
  if composer.chan and composer.chan > 0 and vim.bo[buf].buftype == "terminal" then
    return
  end
  composer.chan = vim.api.nvim_open_term(buf, {
    on_input = function(_, _, _, data)
      vim.schedule(function()
        process_key_stream(data)
      end)
    end,
  })
  vim.bo[buf].buflisted = false
  term_write(
    ANSI.dim
      .. "  acp-chat composer · Enter: send/queue · Ctrl-G: steer · /help for commands"
      .. ANSI.reset
      .. "\r\n"
  )
  M.redraw()
end

--- Find an already-visible bottom horizontal terminal window (such as NvChad's
--- horizontal terminal split) in the current tabpage if one is open.
local function find_existing_bottom_term_win()
  if composer.win and vim.api.nvim_win_is_valid(composer.win) then
    return composer.win
  end
  if composer.buf and vim.api.nvim_buf_is_valid(composer.buf) then
    local wid = vim.fn.bufwinid(composer.buf)
    if wid ~= -1 then
      composer.win = wid
      return wid
    end
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local cfg = vim.api.nvim_win_get_config(win)
    if not cfg.relative or cfg.relative == "" then
      local b = vim.api.nvim_win_get_buf(win)
      local ft = vim.bo[b].filetype or ""
      if ft == "NvTerm_sp" or ft == "NvTerm_bosp" then
        return win
      end
    end
  end
  return nil
end

--- Open (or reuse) the bottom terminal composer window.
--- opts.focus (boolean, default true): focus the terminal window in insert mode.
function M.show(opts)
  opts = opts or {}
  local prev_win = vim.api.nvim_get_current_win()
  local buf = ensure_composer_buffer()
  local cfg = require("agent-nvim").config or {}
  local height = cfg.chat_input_height or 6

  local win = find_existing_bottom_term_win()
  if win and vim.api.nvim_win_is_valid(win) then
    if vim.api.nvim_win_get_buf(win) ~= buf then
      vim.api.nvim_win_set_buf(win, buf)
    end
    composer.win = win
    attach_virtual_term(buf)
  else
    local nvterm = has_nvchad_term()
    if nvterm and type(nvterm.display) == "function" then
      local ratio = math.max(0.12, math.min(0.4, height / math.max(24, vim.o.lines)))
      nvterm.display({
        id = "acp_chat_input",
        pos = "bo sp",
        size = ratio,
        buf = buf,
      })
      composer.win = vim.api.nvim_get_current_win()
      attach_virtual_term(buf)
    else
      vim.cmd("botright " .. tostring(height) .. "split")
      composer.win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(composer.win, buf)
      pcall(vim.api.nvim_set_option_value, "winfixheight", true, { win = composer.win })
      pcall(vim.api.nvim_set_option_value, "number", false, { win = composer.win })
      pcall(vim.api.nvim_set_option_value, "relativenumber", false, { win = composer.win })
      pcall(vim.api.nvim_set_option_value, "signcolumn", "no", { win = composer.win })
      attach_virtual_term(buf)
    end
  end

  M.redraw()

  if opts.focus ~= false then
    if composer.win and vim.api.nvim_win_is_valid(composer.win) then
      vim.api.nvim_set_current_win(composer.win)
      pcall(vim.cmd, "startinsert")
    end
  elseif vim.api.nvim_win_is_valid(prev_win) then
    vim.api.nvim_set_current_win(prev_win)
  end

  return composer.win
end

function M.hide()
  local win = composer.win
  if not win or not vim.api.nvim_win_is_valid(win) then
    if composer.buf and vim.api.nvim_buf_is_valid(composer.buf) then
      local wid = vim.fn.bufwinid(composer.buf)
      win = wid ~= -1 and wid or nil
    end
  end
  if win and vim.api.nvim_win_is_valid(win) and #vim.api.nvim_tabpage_list_wins(0) > 1 then
    pcall(vim.api.nvim_win_close, win, true)
  end
  composer.win = nil
end

function M.is_visible()
  if composer.win and vim.api.nvim_win_is_valid(composer.win) then
    if vim.api.nvim_win_get_buf(composer.win) == composer.buf then
      return true
    end
  end
  if composer.buf and vim.api.nvim_buf_is_valid(composer.buf) then
    return vim.fn.bufwinid(composer.buf) ~= -1
  end
  return false
end

function M.focus()
  return M.show({ focus = true })
end

--- Programmatically feed raw keystrokes into the composer (used by tests or mappings).
function M.feed(data)
  process_key_stream(data)
end

function M.buffer()
  return composer.buf
end

function M.window()
  if M.is_visible() then
    return composer.win or (composer.buf and vim.fn.bufwinid(composer.buf))
  end
  return nil
end

--- Called whenever a chat's turn/queue/session state changes so the prompt badge
--- updates live without disturbing any in-progress typed text.
function M.on_chat_state(_)
  if not composer.chan or composer.chan <= 0 then
    return
  end
  local _, plain = build_prompt()
  if plain ~= composer.last_badge_sig then
    M.redraw()
  end
end

function M.destroy_for_chat(chat)
  if chat and chat.id then
    composer.drafts[chat.id] = nil
  end
end

function M.shutdown_all()
  M.hide()
  if composer.buf and vim.api.nvim_buf_is_valid(composer.buf) then
    pcall(vim.api.nvim_buf_delete, composer.buf, { force = true })
  end
  composer.buf = nil
  composer.chan = nil
  composer.win = nil
  composer.drafts = {}
end

return M
