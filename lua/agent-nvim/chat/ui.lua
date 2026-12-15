--- Chat UI: workspace-native browser-style layout.
---
--- Two layouts (`chat.layout`):
---   "split" (default)
---     1. A read-only (`modifiable = false`) transcript window split off the
---        code window. Its winbar holds one clickable tab per chat plus a `+`
---        tab for a new chat. Transcript buffers stay out of `:ls` and NvChad's
---        `tabufline` unless `chat.listed = true`.
---     2. The terminal composer (`agent-nvim.chat.input`) at the bottom of the
---        same column.
---   "main"
---     1. A listed transcript buffer shown in the main code window (a normal
---        buffer tab in NvChad's `tabufline` / `:ls`).
---     2. The composer in the bottom terminal slot, reusing NvChad's when
---        available.
--- In both, the transcript is selectable for visual yanks and has
--- `gf`/`gF`/`<CR>` (goto file:line) and `gd` (goto symbol/function).

local sessions = require("agent-nvim.chat.sessions")
local markdown = require("agent-nvim.chat.markdown")
local util = require("agent-nvim.util")

local M = {}

local NS = vim.api.nvim_create_namespace("acp_chat_ui")

--- Highlight groups for the chat transcript. Linked (not hard-coded) so the
--- active colorscheme decides the actual colours, and `default = true` so a
--- user's own definition always wins.
---
---   AgentNvimMeta      status lines: spawning / session ready / turn end
---   AgentNvimUser      your prompt echo
---   AgentNvimToolCall  "Tool Call:" lines
---   AgentNvimToolResult "Tool Result:" lines
---   AgentNvimToolError failed tool results
---   AgentNvimSeparator the step separator rule
local CHAT_HL = {
  AgentNvimMeta = { link = "Comment" },
  AgentNvimUser = { link = "Title" },
  AgentNvimToolCall = { link = "Function" },
  AgentNvimToolResult = { link = "Comment" },
  AgentNvimToolError = { link = "DiagnosticError" },
  AgentNvimSeparator = { link = "NonText" },
  AgentNvimChatTab = { link = "TabLine" },
  AgentNvimChatTabSel = { link = "TabLineSel" },
  AgentNvimChatTabFill = { link = "TabLineFill" },
}

local HL_NS = vim.api.nvim_create_namespace("acp_chat_hl")
local hl_ready = false

--- Define the chat highlight groups once. Called when a chat buffer is made.
local function setup_highlights()
  if hl_ready then
    return
  end
  hl_ready = true
  for name, spec in pairs(CHAT_HL) do
    spec.default = true
    pcall(vim.api.nvim_set_hl, 0, name, spec)
  end
end

--- Highlight buffer rows [row, row + count) with a chat group.
local function hl_rows(buf, row, count, group)
  if not group or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local last = vim.api.nvim_buf_line_count(buf)
  for r = row, math.min(row + count - 1, last - 1) do
    if r >= 0 then
      vim.api.nvim_buf_set_extmark(buf, HL_NS, r, 0, {
        end_row = r + 1,
        hl_group = group,
      })
    end
  end
end

local STATUS_ICON = {
  pending = "○",
  in_progress = "◐",
  completed = "●",
  failed = "✗",
}

local KIND_ICON = {
  read = "📖",
  edit = "✏️",
  delete = "🗑",
  move = "📦",
  search = "🔍",
  execute = "▶",
  think = "💭",
  fetch = "🌐",
  other = "•",
}

--- Resolve chat display options, honoring per-chat overrides.
function M.opts(chat)
  local cfg = require("agent-nvim").config.chat or {}
  if chat and chat.opts then
    return vim.tbl_extend("force", cfg, chat.opts)
  end
  return cfg
end

local SPLIT_POSITIONS = { right = true, left = true, below = true, above = true }

--- Active chat layout: "split" (default) or "main".
function M.layout()
  local cfg = require("agent-nvim").config.chat or {}
  return cfg.layout == "main" and "main" or "split"
end

--- Whether transcript buffers are listed (`:ls`, NvChad tabufline).
function M.listed()
  local cfg = require("agent-nvim").config.chat or {}
  if cfg.listed == nil then
    return M.layout() == "main"
  end
  return cfg.listed == true
end

--- Record a block boundary. Blocks shift as lines are inserted above them,
--- so we store extmarks (which track through insertions) rather than raw
--- line numbers. The blocks list is ordered by creation time.
function M.add_block(chat, kind, row)
  chat.blocks = chat.blocks or {}
  local buf = chat.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  -- Anchor the mark to the TOP of the block (left gravity) so lines inserted
  -- below it (as the block grows) don't push the mark down.
  local mark_id = vim.api.nvim_buf_set_extmark(buf, NS, row, 0, { right_gravity = false })
  table.insert(chat.blocks, { kind = kind, mark = mark_id })
  return #chat.blocks
end

--- Get the (0-indexed) line of a block by index in chat.blocks.
local function block_line(chat, idx)
  local b = chat.blocks[idx]
  if not b then
    return nil
  end
  local pos = vim.api.nvim_buf_get_extmark_by_id(chat.buf, NS, b.mark, {})
  return pos[1]
end

--- Jump to the next block from the current cursor position.
function M.jump_next_block(chat)
  if not chat or not chat.blocks or #chat.blocks == 0 then
    return
  end
  local win = sessions.window()
  if not win then
    return
  end
  local cur_row = vim.api.nvim_win_get_cursor(win)[1] - 1
  for i = 1, #chat.blocks do
    local row = block_line(chat, i)
    if row and row > cur_row then
      vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
      return
    end
  end
end

--- Jump to the previous block from the current cursor position.
function M.jump_prev_block(chat)
  if not chat or not chat.blocks or #chat.blocks == 0 then
    return
  end
  local win = sessions.window()
  if not win then
    return
  end
  local cur_row = vim.api.nvim_win_get_cursor(win)[1] - 1
  for i = #chat.blocks, 1, -1 do
    local row = block_line(chat, i)
    if row and row < cur_row then
      vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
      return
    end
  end
end

--- Temporarily unlock `modifiable` on the read-only transcript buffer to apply
--- an internal render update, then re-lock it and advance any tail-following
--- windows (browser sticky-scroll: auto-scrolls unless the user focused the
--- transcript window and scrolled up into history).
local function with_modifiable(buf, fn)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  local old_count = vim.api.nvim_buf_line_count(buf)
  local cur_win = vim.api.nvim_get_current_win()
  local follow_wins = {}
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == buf then
      local cur_row = vim.api.nvim_win_get_cursor(w)[1]
      if w ~= cur_win or cur_row >= math.max(1, old_count - 3) then
        table.insert(follow_wins, w)
      end
    end
  end

  vim.bo[buf].modifiable = true
  local ok, res = pcall(fn)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.bo[buf].modifiable = false
    local new_count = math.max(1, vim.api.nvim_buf_line_count(buf))
    for _, w in ipairs(follow_wins) do
      if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == buf then
        pcall(vim.api.nvim_win_set_cursor, w, { new_count, 0 })
      end
    end
  end
  if not ok then
    error(res)
  end
  return res
end

--- Exclusive end row of the transcript content (total buffer line count).
local function prompt_start_index(buf)
  return vim.api.nvim_buf_line_count(buf)
end

--- Get the exclusive end row of a block: the start of the next block, or the
--- end of the transcript if this is the last block.
local function block_end_row(chat, idx)
  local next_row = block_line(chat, idx + 1)
  if next_row then
    return next_row
  end
  return prompt_start_index(chat.buf)
end

function M.create_buffer(chat_id)
  setup_highlights()
  -- Listed only when the layout or `chat.listed` asks for it, so in the split
  -- layout chats stay out of NvChad's tabufline / `:ls` and get their own
  -- tabs in the chat window's winbar instead.
  local listed = M.listed()
  local buf = vim.api.nvim_create_buf(listed, true)
  vim.api.nvim_buf_set_name(buf, string.format("acp-chat://ai-chat-%s.md", chat_id))
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = listed
  vim.bo[buf].filetype = "acpchat"
  vim.bo[buf].path = ".,,**"
  vim.b[buf].acp_chat_id = tostring(chat_id)
  vim.b[buf].completion = false
  vim.b[buf].cmp_enabled = false

  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "# AI Chat #" .. chat_id,
    "",
  })
  vim.bo[buf].modifiable = false

  if listed and type(vim.t.bufs) == "table" and not vim.tbl_contains(vim.t.bufs, buf) then
    local tbufs = vim.t.bufs
    table.insert(tbufs, buf)
    vim.t.bufs = tbufs
    pcall(vim.cmd, "redrawtabline")
  end

  return buf
end

--- Append lines to the bottom of the read-only transcript. Returns the 0-indexed
--- row of the first appended line.
function M.insert_above_prompt(buf, lines)
  if not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  local safe_lines = {}
  for _, line in ipairs(lines or {}) do
    local s = tostring(line or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    if s:find("\n", 1, true) then
      for _, part in ipairs(vim.split(s, "\n", { plain = true })) do
        table.insert(safe_lines, part)
      end
    else
      table.insert(safe_lines, s)
    end
  end
  return with_modifiable(buf, function()
    local plr = prompt_start_index(buf)
    -- On a brand-new buffer whose trailing line is empty, overwrite that trailing
    -- blank only if it's row 1? Keep simple append at `plr`.
    vim.api.nvim_buf_set_lines(buf, plr, plr, false, safe_lines)
    return plr
  end)
end

--- Width of the text area inside the chat window: winwidth() minus the space
--- taken by line numbers and the sign column. Using the raw window width (or
--- the editor's column count) over-counts by textoff, so a rule sized to it
--- wraps onto a second screen line.
local function text_width()
  local win = sessions.window()
  local width
  if win then
    local ok, info = pcall(vim.fn.getwininfo, win)
    if ok and info[1] and info[1].width then
      width = info[1].width - (info[1].textoff or 0)
    else
      width = vim.fn.winwidth(win)
    end
  else
    width = vim.o.columns
  end
  return math.max(8, math.min(math.floor(width), 250))
end

local function separator_width()
  -- Leave one column of slack so a rule never sits flush against the edge.
  return math.max(8, text_width() - 1)
end

local function chat_opts(chat)
  return M.opts(chat)
end

--- True when a line is a rule (only rule characters, optionally indented).
---
--- Lua patterns operate on BYTES, so a character class like "^─+$" cannot match
--- a multi-byte rule — the `+` binds to the last byte only. Strip the rule
--- character and whitespace, then require the remainder to be empty.
---
--- `char` is the configured rule character; a single character may expand to
--- multiple bytes, so it is removed by plain (non-pattern) substitution.
local function is_rule_line(line, char)
  if line == nil or line == "" then
    return false
  end
  char = char or "─"
  if char == "" then
    return false
  end
  return (line:gsub(char, "", nil):gsub("%s", "")) == ""
end

--- True when the nearest non-blank line above the prompt is already a rule.
--- Rules come from several sources (step boundaries, card edges); without this
--- check two of them land back to back and read as noise.
local function prev_line_is_rule(buf, char)
  local plr = prompt_start_index(buf)
  for row = plr - 1, 0, -1 do
    local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
    if line == nil then
      break
    end
    if not line:match("^%s*$") then
      return is_rule_line(line, char)
    end
  end
  return false
end

--- Drop trailing blank lines just above the prompt. Boundaries may have left
--- one behind; removing it keeps the transcript tight and lets a following rule
--- see the real previous line.
local function trim_trailing_blanks(buf)
  with_modifiable(buf, function()
    local plr = prompt_start_index(buf)
    local row = plr - 1
    while row >= 1 do
      local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
      if line and line:match("^%s*$") then
        vim.api.nvim_buf_set_lines(buf, row, row + 1, false, {})
        row = row - 1
      else
        break
      end
    end
  end)
end

--- Draw a full-width rule, highlighting it as a block separator.
---
--- A blank line is inserted AFTER the rule so content that follows is visually
--- separated from the boundary. Skips when the line above is already a rule, so
--- adjacent boundaries (a step separator meeting a card edge) collapse into one.
--- Pass force to override. Returns ok, row (row is nil when collapsed away).
local function insert_rule(chat, force)
  trim_trailing_blanks(chat.buf)
  local opts = chat_opts(chat)
  local char = opts.rule_char
  if char == nil then
    char = "─"
  end
  if char == "" then
    return false, nil
  end
  if not force and prev_line_is_rule(chat.buf, char) then
    return true, nil
  end
  local width = opts.rule_width or 40
  local indent = opts.rule_indent or 2
  local line = string.rep(" ", indent) .. string.rep(char, math.max(1, width))
  local row = M.insert_above_prompt(chat.buf, { line })
  if row then
    hl_rows(chat.buf, row, 1, "AgentNvimSeparator")
    return true, row
  end
  return false, nil
end

--- Emoji prefix helper. When emojis are disabled, returns the (possibly empty)
--- plain marker so lines stay terse.
local function use_emoji(chat)
  return chat_opts(chat).emoji ~= false
end

--- Draw a rule separating one step of the conversation from the next.
---
--- The transcript is grouped by assistant messageId: each round of the agent
--- loop (reasoning, message, tool calls) arrives under one id, and a new id
--- means a new step.
---
--- With tool cards enabled this is a no-op: the card edges already mark where
--- each batch begins and ends, and a step rule on top of them just doubles the
--- rules. It remains useful with tool_cards = false, where nothing else
--- delineates the steps.
---
--- A rule is drawn only when a caller has requested one AND there is already
--- agent/tool content above to separate from — so a brand-new session does not
--- open with a stray rule, and repeated requests at the same point are
--- collapsed into one.
function M.ensure_separator(chat)
  if chat_opts(chat).tool_cards ~= false then
    chat.needs_sep = false
    return false
  end
  if not chat.needs_sep then
    return false
  end

  -- Anything above that is not the user's own prompt or a status line.
  local has_content = false
  for _, b in ipairs(chat.blocks or {}) do
    if b.kind ~= "user" and b.kind ~= "status" then
      has_content = true
      break
    end
  end
  if not has_content then
    chat.needs_sep = false
    return false
  end

  -- Collapse repeated requests with nothing added in between.
  if chat.last_sep_at and chat.last_sep_at == #chat.blocks then
    chat.needs_sep = false
    return false
  end

  chat.needs_sep = false
  if (chat_opts(chat).step_separator or "─") == "" then
    return false
  end

  -- insert_rule() collapses against an existing rule and trims stray blanks.
  local ok, row = insert_rule(chat)
  if not ok then
    return false
  end
  if row then
    M.add_block(chat, "separator", row)
  end
  chat.last_sep_at = #chat.blocks
  return true
end

--- Request a separator before the next content is added.
function M.request_separator(chat)
  chat.needs_sep = true
end

--- Replace a single line at `row` (0-indexed) with `text`.
function M.replace_line(buf, row, text)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  with_modifiable(buf, function()
    vim.api.nvim_buf_set_lines(buf, row, row + 1, false, { text })
  end)
end

--- Append streamed text from the agent. Chunks may arrive split across line
--- boundaries; we keep a cursor at chat.stream_line pointing to the "open"
--- line, and chat.stream_buffer holds whatever we've accumulated for THAT
--- LINE ONLY. Each chunk:
---   1. Finds any newlines in (stream_buffer + chunk).
---   2. The prefix up to the last \n becomes finalized lines (left in place).
---   3. The remainder after the last \n becomes the new open-line content.
---
--- The first time we stream after a non-stream event, we insert a fresh
--- header line and make it the open line. The agent message body is raw
--- markdown, so the prefix is dropped from the open line and the whole block
--- is highlighted by the markdown renderer.
local AGENT_PREFIX = "🤖 "
local THOUGHT_PREFIX = "💭 "

local function stream_prefix(chat, kind)
  local opts = chat_opts(chat)
  -- When markdown rendering is on, the message body is parsed as raw markdown,
  -- so prepending an emoji prefix would corrupt headings/code. No prefix then.
  if opts.markdown ~= false then
    return ""
  end
  if kind == "agent_thought_chunk" then
    return opts.emoji ~= false and THOUGHT_PREFIX or ""
  end
  return opts.emoji ~= false and AGENT_PREFIX or ""
end

--- Set the chat window's conceal options so markdown delimiters (**, `, ...)
--- hide when markdown rendering is on.
function M._apply_conceal(win, chat)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  local level = M.opts(chat).markdown == false and 0 or 2
  pcall(vim.api.nvim_set_option_value, "conceallevel", level, { win = win })
  pcall(vim.api.nvim_set_option_value, "concealcursor", "nc", { win = win })
end

--- Re-render a streamed agent block's markdown, if enabled. The block spans
--- rows [block_line, prompt_start). Throttled so we don't re-parse on every
--- tiny chunk.
function M._render_agent_markdown(chat, block_idx)
  local opts = chat_opts(chat)
  if opts.markdown == false then
    return
  end
  if not chat.blocks or not block_idx then
    return
  end
  local buf = chat.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local start_row = block_line(chat, block_idx)
  if not start_row then
    return
  end
  -- Render ONLY this block's rows as its own markdown document. Rendering from
  -- the block start all the way to the prompt would span multiple blocks; an
  -- unclosed code fence (or other construct) in an earlier block would then
  -- swallow the highlighting of every block after it.
  local end_row = block_end_row(chat, block_idx)
  if end_row <= start_row then
    return
  end
  markdown.apply(buf, start_row, end_row)
end

--- In markdown mode, rewrite the open agent block with the accumulated message.
--- The block is a single contiguous region [block_line, prompt_start); we
--- replace its current lines with the message split into lines.
function M._rewrite_agent_block(chat)
  local block_idx = chat.stream_block_idx
  if not block_idx then
    return
  end
  local buf = chat.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local start_row = block_line(chat, block_idx)
  if not start_row then
    return
  end
  local end_row = prompt_start_index(buf)
  if start_row >= end_row then
    return
  end
  local lines = vim.split(chat.stream_buffer or "", "\n", { plain = true })
  -- A trailing newline yields a trailing empty line; drop it so the message
  -- ends cleanly at the prompt / next block.
  while #lines > 1 and lines[#lines] == "" do
    table.remove(lines)
  end
  with_modifiable(buf, function()
    vim.api.nvim_buf_set_lines(buf, start_row, end_row, false, lines)
  end)
end

--- Throttle live markdown re-rendering while text keeps streaming.
function M._schedule_markdown_render(chat)
  local block_idx = chat.stream_block_idx
  if not block_idx or chat._md_timer then
    return
  end
  local now = vim.loop.hrtime() / 1e6 -- ms
  if (chat._md_last or 0) > now - 150 then
    return
  end
  chat._md_last = now
  chat._md_timer = vim.fn.timer_start(120, function()
    chat._md_timer = nil
    -- Skip if the stream moved on (a fresh block or the final render).
    if chat.stream_block_idx == block_idx then
      M._render_agent_markdown(chat, block_idx)
    end
  end)
end

function M.stream_text(chat, kind, text, message_id)
  local buf = chat.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end

  -- A step boundary: a new assistant messageId means the agent started
  -- another round of its loop (fresh reasoning + a new batch of tool calls).
  -- Close any open tool card so each batch gets its own.
  --
  -- Tracked separately from stream_msg_id because end_stream() clears that
  -- whenever a tool call interrupts the stream, so it would be nil exactly
  -- when we need it (a thought arriving after tool calls).
  if message_id ~= nil and chat.last_msg_id ~= nil and chat.last_msg_id ~= message_id then
    if chat.card then
      chat.card = nil
      local ok, row = insert_rule(chat)
      if ok and row then
        M.add_block(chat, "card_bottom", row)
      end
    end
    M.request_separator(chat)
    M.ensure_separator(chat)
  end
  if message_id ~= nil then
    chat.last_msg_id = message_id
  end

  -- A new message starts when the stream kind OR the message id changes.
  if chat.stream_kind ~= kind or (message_id ~= nil and chat.stream_msg_id ~= message_id) then
    -- Finalize the previous message's markdown before starting a new block.
    if chat.stream_kind ~= nil and chat.stream_kind ~= "agent_thought_chunk" then
      M._render_agent_markdown(chat, chat.stream_block_idx)
    end
    -- Start a new streamed block.
    local row = M.insert_above_prompt(buf, { "" })
    chat.stream_kind = kind
    chat.stream_msg_id = message_id
    chat.stream_line = prompt_start_index(buf) - 1
    chat.stream_buffer = ""
    chat.stream_prefix = stream_prefix(chat, kind)
    chat.stream_block_idx = nil
    if row then
      local block_type = kind == "agent_thought_chunk" and "thought" or "agent"
      chat.stream_block_idx = M.add_block(chat, block_type, row)
    end
  end

  if text == "" then
    -- A boundary-only chunk (new messageId, no text): nothing to append.
    return
  end

  if chat_opts(chat).markdown ~= false and kind ~= "agent_thought_chunk" then
    -- Markdown mode: accumulate the WHOLE message and rewrite the block region
    -- in place (throttled). This keeps code fences and structure intact across
    -- arbitrary chunk boundaries.
    --
    -- Text goes in raw; markdown is applied by extmarks on top of it. When
    -- live_markdown is disabled we skip the in-flight highlight pass entirely
    -- and let end_stream() apply it once, when the message is complete.
    chat.stream_buffer = (chat.stream_buffer or "") .. text
    M._rewrite_agent_block(chat)
    if chat_opts(chat).live_markdown ~= false then
      M._schedule_markdown_render(chat)
    end
    return
  end

  -- Non-markdown mode: incremental per-line streaming with emoji prefix.
  local combined = (chat.stream_buffer or "") .. text
  local last_nl = nil
  -- Find the last newline in the combined string.
  for i = #combined, 1, -1 do
    if combined:sub(i, i) == "\n" then
      last_nl = i
      break
    end
  end

  local pre_lines, open_text
  if last_nl then
    pre_lines = vim.split(combined:sub(1, last_nl - 1), "\n", { plain = true })
    open_text = combined:sub(last_nl + 1)
  else
    pre_lines = nil
    open_text = combined
  end

  -- Rewrite the open line with everything up to (and not including) the last \n.
  if pre_lines and #pre_lines > 0 then
    local first = pre_lines[1]
    M.replace_line(buf, chat.stream_line, chat.stream_prefix .. first)
    if #pre_lines > 1 then
      local rest = {}
      for i = 2, #pre_lines do
        table.insert(rest, chat.stream_prefix .. pre_lines[i])
      end
      M.insert_above_prompt(buf, rest)
    end
    -- Open a fresh line for what's still flowing — but only if there IS
    -- still content beyond the last \n. Otherwise, end the stream so the
    -- next chunk starts a fresh block (avoids a trailing blank prefix line).
    if open_text ~= "" then
      M.insert_above_prompt(buf, { chat.stream_prefix .. open_text })
      chat.stream_line = prompt_start_index(buf) - 1
      chat.stream_buffer = open_text
    else
      M.end_stream(chat)
    end
  else
    -- All within the open line: rewrite it.
    M.replace_line(buf, chat.stream_line, chat.stream_prefix .. open_text)
    chat.stream_buffer = open_text
  end
end

--- End the current streamed block so the next chunk starts fresh.
function M.end_stream(chat)
  if chat._md_timer then
    vim.fn.timer_stop(chat._md_timer)
    chat._md_timer = nil
  end
  -- Finalize markdown for the just-finished agent block.
  if chat.stream_kind ~= "agent_thought_chunk" then
    M._render_agent_markdown(chat, chat.stream_block_idx)
  end
  chat.stream_kind = nil
  chat.stream_line = nil
  chat.stream_buffer = nil
  chat.stream_block_idx = nil
  chat.stream_msg_id = nil
end

--- Keys worth surfacing in an argument summary, in display order. Anything
--- else is appended afterwards only if it is a short scalar.
local ARG_KEYS = {
  "path",
  "file",
  "query",
  "pattern",
  "command",
  "url",
  "uri",
  "name",
  "source",
  "line",
}

--- Args holding source text rather than an identifier. They are never worth
--- one line, so they are skipped when summarizing.
local ARG_SKIP = {
  old_string = true,
  new_string = true,
  content = true,
  text = true,
  new_text = true,
  old_text = true,
  lines = true,
  edits = true,
  _meta = true,
}

--- Max characters for one summarized value; summaries must never wrap.
local MAX_VALUE_CHARS = 44

--- Flatten a value onto a single clipped line. Tool results routinely contain
--- whole files, so take the first line before clipping.
local function clip(value, limit)
  local text = tostring(value)
  local nl = text:find("\n", 1, true)
  if nl then
    text = text:sub(1, nl - 1)
  end
  text = vim.trim((text:gsub("%s+", " ")))
  limit = limit or MAX_VALUE_CHARS
  if vim.fn.strchars(text) > limit then
    text = vim.fn.strcharpart(text, 0, limit - 1) .. "…"
  end
  return text
end

--- Pull a displayable scalar out of a JSON value, or nil when it is a
--- structure (which has no meaningful one-line form).
local function scalar(value)
  if type(value) == "string" then
    return value ~= "" and value or nil
  elseif type(value) == "number" or type(value) == "boolean" then
    return tostring(value)
  end
  return nil
end

--- Summarize a tool call's raw input as "key: value, …", preferring the keys
--- that identify what the call touches so long payloads stay readable.
local function format_args(raw_input)
  if type(raw_input) ~= "table" then
    return nil
  end

  local parts, seen = {}, {}

  -- read_file's range reads better as one "lines: 12-40" than as two keys.
  local from, to = scalar(raw_input.start_line), scalar(raw_input.end_line)
  local range_text
  if from or to then
    seen.start_line, seen.end_line = true, true
    range_text = "lines: " .. (from and to and (from .. "-" .. to) or from or to)
  end

  local function add(key, value, limit)
    if seen[key] then
      return
    end
    local text = scalar(value)
    if not text then
      return
    end
    seen[key] = true
    parts[#parts + 1] = string.format("%s: %s", key, clip(text, limit))
  end

  for _, key in ipairs(ARG_KEYS) do
    add(key, raw_input[key])
  end

  -- Keep the range next to the path it applies to, mirroring how the caller
  -- spells the request ("main.rs, lines: 3-5").
  if range_text and #parts > 0 then
    table.insert(parts, 2, range_text)
  elseif range_text then
    table.insert(parts, range_text)
  end

  -- Remaining scalar args, sorted so the line is stable across updates.
  local rest = {}
  for key in pairs(raw_input) do
    if not seen[key] and not ARG_SKIP[key] then
      rest[#rest + 1] = key
    end
  end
  table.sort(rest)
  for _, key in ipairs(rest) do
    if #parts >= 3 then
      break
    end
    add(key, raw_input[key], 24)
  end

  if #parts == 0 then
    return nil
  end
  return table.concat(parts, ", ")
end

--- First text block of a tool-call content list.
local function content_text(update)
  for _, block in ipairs(update.content or {}) do
    if block.type == "content" and type(block.content) == "table" and block.content.type == "text" then
      return block.content.text
    end
  end
  return nil
end

--- Path of the first diff block, when the call reported a file modification.
local function content_diff_path(update)
  for _, block in ipairs(update.content or {}) do
    if block.type == "diff" and block.path then
      return block.path
    end
  end
  return nil
end

--- Resolve the tool's short name. goose puts the raw name (e.g. "read_file")
--- under _meta.goose.toolCall.toolName; otherwise reverse the human title
--- ("Read File · main.rs" -> "read_file").
---
--- Returns nil when the update carries no naming information at all — many
--- tool_call_update payloads contain only a status, and the caller must fall
--- back to the name captured from the opening tool_call.
local function tool_name(update)
  local meta = update._meta
  local raw = meta and meta.goose and meta.goose.toolCall and meta.goose.toolCall.toolName
  if type(raw) == "string" and raw ~= "" then
    return raw:match("__(.+)$") or raw
  end
  local title = update.title
  if type(title) ~= "string" or title == "" then
    return nil
  end
  local base = vim.trim(title:match("^(.-)%s+·") or title)
  if base == "" then
    return nil
  end
  return (base:gsub("%s+", "_"):lower())
end

--- Parenthetical summary for the result line. Prefers structured output when
--- the agent reports it, then file diffs, then the first text block.
local function format_result(update)
  local status = update.status or "completed"
  if status == "failed" then
    local err = content_text(update) or scalar(update.rawOutput)
    return err and ("failed: " .. clip(err)) or "failed"
  end

  -- Structured output is the tool's own machine-readable summary.
  local raw = update.rawOutput
  if type(raw) == "string" and raw ~= "" then
    return "result: " .. clip(raw)
  elseif type(raw) == "table" then
    -- Show the human-readable payload when there is one, so a JSON blob's
    -- escaped newlines do not dominate the line.
    for _, key in ipairs({ "output", "stdout", "text" }) do
      local v = raw[key]
      if type(v) == "string" and vim.trim(v) ~= "" then
        return "result: " .. clip(v)
      end
    end
    local keys = {}
    for key in pairs(raw) do
      keys[#keys + 1] = key
    end
    table.sort(keys)
    local parts = {}
    for _, key in ipairs(keys) do
      if #parts >= 3 then
        break
      end
      local text = scalar(raw[key])
      if text then
        parts[#parts + 1] = string.format("%s: %s", key, clip(text, 30))
      end
    end
    if #parts > 0 then
      return "result: " .. table.concat(parts, ", ")
    end
  end

  local path = content_diff_path(update)
  if path then
    return "diff: " .. clip(path)
  end

  local text = content_text(update)
  if text and vim.trim(text) ~= "" then
    return "result: " .. clip(text)
  end

  return status
end

--- The stable request line, e.g. "  ▸ read_file (path: main.rs, lines: 3)".
--- The arrow points away from the agent, marking the outgoing call. In plain
--- (non-card) mode a "Tool Call:" label is used instead.
local function format_call_line(chat, name, update)
  local args = format_args(update.rawInput)
  local body = args and string.format("%s (%s)", name, args) or name
  local opts = chat_opts(chat)
  if opts.tool_cards == false then
    return "Tool Call: " .. body
  end
  local arrow = opts.card_arrows ~= false and "▸ " or ""
  if not use_emoji(chat) then
    return "  " .. arrow .. body
  end
  local icon = KIND_ICON[update.kind or "other"] or KIND_ICON.other
  return string.format("  %s%s %s", arrow, icon, body)
end

--- Clip a single line to `limit` characters (no newline handling).
local function clip_line(text, limit)
  if vim.fn.strchars(text) > limit then
    return vim.fn.strcharpart(text, 0, limit - 1) .. "…"
  end
  return text
end

--- Best displayable body for a result's preview block.
---
--- Structured output is preferred only for its human-readable payload: the raw
--- structured form is a JSON blob whose newlines are escaped, so it renders as
--- one unreadable line. The tool's own text body generally reads better and is
--- usually the richer of the two.
local function result_body(update)
  local raw = update.rawOutput
  if type(raw) == "table" then
    for _, key in ipairs({ "output", "stdout", "text" }) do
      local v = raw[key]
      if type(v) == "string" and vim.trim(v) ~= "" then
        return v
      end
    end
  end
  local text = content_text(update)
  if text and vim.trim(text) ~= "" then
    return text
  end
  if type(raw) == "string" and vim.trim(raw) ~= "" then
    return raw
  end
  return nil
end

--- Full displayable lines for a tool result (used when expanding a folded tool
--- card via `<Tab>` / `za`). Prefers diff hunks when present, then result_body.
local function full_result_lines(update)
  local diff_lines = {}
  for _, block in ipairs(update.content or {}) do
    if block.type == "diff" then
      if block.path then
        table.insert(diff_lines, "    diff: " .. tostring(block.path))
      end
      if type(block.oldText) == "string" and block.oldText ~= "" then
        for _, l in ipairs(vim.split((block.oldText:gsub("\n$", "")), "\n", { plain = true })) do
          table.insert(diff_lines, "    - " .. l)
        end
      end
      if type(block.newText) == "string" and block.newText ~= "" then
        for _, l in ipairs(vim.split((block.newText:gsub("\n$", "")), "\n", { plain = true })) do
          table.insert(diff_lines, "    + " .. l)
        end
      end
    end
  end
  if #diff_lines > 0 then
    return diff_lines
  end

  local body = result_body(update)
  if (not body or body == "") and update.rawOutput ~= nil then
    if type(update.rawOutput) == "string" then
      body = update.rawOutput
    elseif type(update.rawOutput) == "table" then
      body = vim.inspect(update.rawOutput)
    end
  end
  if not body or body == "" then
    return {}
  end
  local raw = vim.split((body:gsub("%s+$", "")), "\n", { plain = true })
  local out = {}
  for _, line in ipairs(raw) do
    table.insert(out, "    " .. line)
  end
  return out
end

--- Pretty-print `rawInput` parameters for Level 2 (full) tool fold view.
local function format_raw_input_lines(raw_input)
  if raw_input == nil then
    return {}
  end
  local out = {}
  if type(raw_input) == "string" then
    if vim.trim(raw_input) == "" then
      return {}
    end
    for _, l in ipairs(vim.split(raw_input:gsub("\r\n", "\n"), "\n", { plain = true })) do
      table.insert(out, "      " .. l)
    end
    return out
  end
  if type(raw_input) ~= "table" then
    return { "      " .. tostring(raw_input) }
  end
  local keys = {}
  for k in pairs(raw_input) do
    table.insert(keys, k)
  end
  if #keys == 0 then
    return {}
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  for _, k in ipairs(keys) do
    local v = raw_input[k]
    if type(v) == "string" and v:find("\n", 1, true) then
      table.insert(out, string.format("      %s: |", tostring(k)))
      for _, l in ipairs(vim.split(v:gsub("\r\n", "\n"), "\n", { plain = true })) do
        table.insert(out, "        " .. l)
      end
    elseif type(v) == "table" then
      local encoded = vim.inspect(v)
      if encoded:find("\n", 1, true) then
        table.insert(out, string.format("      %s:", tostring(k)))
        for _, l in ipairs(vim.split(encoded, "\n", { plain = true })) do
          table.insert(out, "        " .. l)
        end
      else
        table.insert(out, string.format("      %s: %s", tostring(k), encoded))
      end
    else
      table.insert(out, string.format("      %s: %s", tostring(k), tostring(v)))
    end
  end
  return out
end

local function build_full_detail_lines(raw_input, full_lines)
  local param_lines = format_raw_input_lines(raw_input)
  local detail = {}
  if #param_lines > 0 then
    table.insert(detail, "    ▸ params:")
    vim.list_extend(detail, param_lines)
    table.insert(detail, "    ◂ output:")
    if #full_lines > 0 then
      vim.list_extend(detail, full_lines)
    else
      table.insert(detail, "      (empty)")
    end
  else
    vim.list_extend(detail, full_lines)
  end
  return detail
end

--- Preview lines shown inside a card: up to `max` lines of the result body,
--- indented and clipped to the window so they never wrap, followed by an
--- elision marker when the body was longer.
local function preview_lines(update, max)
  local body = result_body(update)
  if not body then
    return {}
  end
  local raw = vim.split((body:gsub("%s+$", "")), "\n", { plain = true })
  local avail = math.max(20, text_width() - 6)
  local out = {}
  for i = 1, math.min(#raw, max) do
    out[#out + 1] = "    " .. clip_line(vim.trim(raw[i], " "), avail)
  end
  if #raw > max then
    local more = #raw - max
    out[#out + 1] = string.format("    … (%d more line%s)", more, more == 1 and "" or "s")
  end
  return out
end

--- The closing line of a card, e.g. "  ◂ read_file (result: 3 lines read)".
--- The arrow points back toward the agent, marking the returning result. In
--- plain (non-card) mode a "Tool Result:" label is used instead.
--- The summary is clipped to the window so the line never wraps.
local function format_close_line(chat, name, update, summary)
  local opts = chat_opts(chat)
  if opts.tool_cards == false then
    return string.format("Tool Result: %s (%s)", name, clip_line(summary, math.max(16, text_width() - 16)))
  end
  local arrow = opts.card_arrows ~= false and "◂ " or ""
  local prefix = ""
  if use_emoji(chat) then
    prefix = (STATUS_ICON[update.status or "completed"] or "?") .. " "
  end
  local head = string.format("  %s%s%s", prefix, arrow, name)
  local avail = math.max(16, text_width() - vim.fn.strchars(head) - 3)
  return string.format("%s (%s)", head, clip_line(summary, avail))
end

local function format_tool_label(chat, update)
  -- ACP tool_call may include title, kind, and locations.
  local kind = update.kind or "other"
  local title = update.title or "tool call"
  -- Prefer location path or first diff path if title is generic. goose already
  -- folds the path into the title ("Read File · main.rs"), so only append it
  -- when the title does not already carry it.
  local path
  if update.locations and #update.locations > 0 and update.locations[1].path then
    path = update.locations[1].path
  else
    path = content_diff_path(update)
  end
  if path and not title:find(path, 1, true) then
    title = title .. " " .. path
  end

  if not use_emoji(chat) then
    -- Terse plain line: a single status glyph followed by the title.
    local sicon = STATUS_ICON[update.status or "pending"] or "?"
    return string.format("%s %s", sicon, title)
  end
  local kicon = KIND_ICON[kind] or KIND_ICON.other
  local sicon = STATUS_ICON[update.status or "pending"] or "?"
  return string.format("%s %s %s", sicon, kicon, title)
end

--- Render a tool call as part of a bordered card:
---
---   ─────────────────────────────────────────────
---     ▸ read_file (path: src/main.rs, lines: 12-40)
---     ▸ run (command: cargo test)
---     ◂ run (result: exit_code: 0, stdout: ok)
---         test result: ok. 412 passed
---     ◂ read_file (result: 3 lines read)
---         File: src/main.rs (562 lines total)
---   ─────────────────────────────────────────────
---
--- Calls are grouped: the opening rule is drawn when a call starts and no card
--- is already open, so calls issued together (one batch of the agent's loop)
--- share a card. Results append inside the card as they arrive, and the closing
--- rule is drawn once every call in the group has finished — which also marks
--- the block's full extent, for editing it after the fact.
local function render_tool_call_lines(chat, update)
  local buf = chat.buf
  local id = update.toolCallId
  if not id then
    return
  end
  local opts = chat_opts(chat)
  local cards = opts.tool_cards ~= false

  chat.tool_lines = chat.tool_lines or {}
  local entry = chat.tool_lines[id]
  local status = update.status or "pending"

  if not entry then
    entry = { call_line = nil, close_line = nil }
    chat.tool_lines[id] = entry
  end

  -- goose's tool_call_update carries only the *changed* fields. The args and
  -- the title typically arrive ONCE, on the opening tool_call, which may be
  -- followed by bare status-only updates — so cache everything needed to draw
  -- the card later rather than re-deriving it from each update.
  if update.rawInput ~= nil then
    entry.rawInput = update.rawInput
  end
  if update.kind ~= nil then
    entry.kind = update.kind
  end
  -- tool_name() returns nil for status-only updates, so the label captured
  -- from the opening tool_call survives rather than degrading to "tool".
  entry.name = tool_name(update) or entry.name or "tool"
  local name = entry.name

  -- Draw from the cached view of the call, not just this update: the args may
  -- have arrived several updates ago.
  local view = {
    rawInput = entry.rawInput,
    kind = entry.kind,
  }

  -- Defer pure 'pending' renders: an in_progress update usually follows
  -- immediately, which is when the call actually starts.
  if not entry.call_line and status ~= "pending" then
    M.ensure_separator(chat)
    if cards then
      -- Open the card if this is the first call in the current batch. Close
      -- any open content/turn card first: the agent's prose up to this point
      -- is its own framed block, and the batch belongs in its own card.
      if not chat.card then
        M.close_card(chat)
        chat.card = { ids = {} }
        insert_rule(chat)
      end
      chat.card.ids[id] = true
    end
    trim_trailing_blanks(buf)
    entry.call_line = M.insert_above_prompt(buf, { format_call_line(chat, name, view) }) or 0
    entry.call_mark = vim.api.nvim_buf_set_extmark(buf, NS, entry.call_line, 0, { right_gravity = false })
    hl_rows(buf, entry.call_line, 1, "AgentNvimToolCall")
    M.add_block(chat, "tool", entry.call_line)
  end

  local terminal = status == "completed" or status == "failed"
  if not terminal then
    return
  end
  if entry.close_line then
    -- Already reported (duplicate terminal update).
    return
  end

  local is_err = status == "failed"
  local full_lines = full_result_lines(update)
  local detail_lines = build_full_detail_lines(entry.rawInput, full_lines)
  local fold_enabled = opts.fold_tool_output ~= false
  local preview_max = opts.tool_preview_lines or 2
  local level1_lines = preview_lines(update, preview_max)
  local has_preview = (#full_lines > preview_max) and (#level1_lines > 0)
  local previews = {}
  if not is_err and not fold_enabled then
    previews = level1_lines
  end
  local summary = format_result(update)
  local base_close = format_close_line(chat, name, update, summary)

  if not cards then
    -- Plain mode: a single result line, no card rules.
    local row = M.insert_above_prompt(buf, { base_close }) or 0
    entry.close_line = row
    hl_rows(buf, row, 1, is_err and "AgentNvimToolError" or "AgentNvimToolResult")
    M.add_block(chat, "tool_result", row)
    return
  end

  local has_fold = #detail_lines > 0
  local fold_badge = ""
  if has_fold then
    if #full_lines > 0 then
      fold_badge = string.format("  [+%dL, za]", #full_lines)
    else
      fold_badge = "  [+params, za]"
    end
  end
  local header_line = base_close .. fold_badge
  local block = { header_line }
  for _, p in ipairs(previews) do
    block[#block + 1] = p
  end
  local row = M.insert_above_prompt(buf, block)
  if row then
    entry.close_line = row
    entry.is_err = is_err
    entry.header_base = base_close
    entry.full_lines = full_lines
    entry.full_detail_lines = detail_lines
    entry.preview_lines = level1_lines
    entry.has_preview = has_preview
    entry.collapsed_previews = previews
    entry.body_count = #previews
    entry.fold_level = 0
    entry.expanded = false
    entry.header_mark = vim.api.nvim_buf_set_extmark(buf, NS, row, 0, { right_gravity = false })
    hl_rows(buf, row, 1, is_err and "AgentNvimToolError" or "AgentNvimToolResult")
    if #previews > 0 then
      hl_rows(buf, row + 1, #previews, "AgentNvimToolResult")
    end
    M.add_block(chat, "tool_result", row)
  end

  -- Close the card once every call in the batch has reported.
  if chat.card and chat.card.ids[id] then
    chat.card.ids[id] = nil
    local remaining = 0
    for _ in pairs(chat.card.ids) do
      remaining = remaining + 1
    end
    if remaining == 0 then
      chat.card = nil
      local ok, last_row = insert_rule(chat)
      if ok and last_row then
        M.add_block(chat, "card_bottom", last_row)
      end
    end
  end
end

local function apply_tool_fold_level(chat, entry, target_level)
  local buf = chat.buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local detail = entry and entry.full_detail_lines
  if not entry or not entry.header_mark or not detail or #detail == 0 then
    return false
  end
  target_level = math.max(0, math.min(2, target_level))
  if target_level == 1 and not entry.has_preview then
    target_level = (entry.fold_level or 0) == 0 and 2 or 0
  end
  if (entry.fold_level or 0) == target_level then
    return false
  end

  local pos = vim.api.nvim_buf_get_extmark_by_id(buf, NS, entry.header_mark, {})
  local hrow = pos[1]
  if not hrow then
    return false
  end

  local old_count = entry.body_count or 0
  local new_body, badge
  if target_level == 0 then
    new_body = entry.collapsed_previews or {}
    local n = #(entry.full_lines or {})
    badge = n > 0 and string.format("  [+%dL, za]", n) or "  [+params, za]"
  elseif target_level == 1 then
    new_body = entry.preview_lines or {}
    badge = "  [preview, za:full zc:fold]"
  else
    new_body = detail
    badge = "  [-full, za]"
  end

  local replacement = { (entry.header_base or "") .. badge }
  for _, l in ipairs(new_body) do
    table.insert(replacement, l)
  end

  with_modifiable(buf, function()
    vim.api.nvim_buf_set_lines(buf, hrow, hrow + 1 + old_count, false, replacement)
  end)

  entry.fold_level = target_level
  entry.expanded = target_level > 0
  entry.body_count = #new_body
  hl_rows(buf, hrow, 1, entry.is_err and "AgentNvimToolError" or "AgentNvimToolResult")
  if #new_body > 0 then
    hl_rows(buf, hrow + 1, #new_body, "AgentNvimToolResult")
  end
  return true
end

local function next_tool_fold_level(entry, action)
  local cur = entry.fold_level or 0
  if action == "full" then
    return 2
  elseif action == false then
    return 0
  elseif action == "open" or action == true then
    if cur == 0 then
      return entry.has_preview and 1 or 2
    end
    return 2
  elseif action == "close" then
    if cur == 2 and entry.has_preview then
      return 1
    end
    return 0
  end
  -- Default toggle cycle: 0 -> 1 (if preview) -> 2 -> 0
  if cur == 0 then
    return entry.has_preview and 1 or 2
  elseif cur == 1 then
    return 2
  else
    return 0
  end
end

local function is_foldable_message_block(chat, idx, b)
  if not b or (b.kind ~= "user" and b.kind ~= "agent" and b.kind ~= "thought") then
    return false
  end
  if chat.stream_block_idx == idx and chat.stream_kind ~= nil then
    return false
  end
  return true
end

local function apply_message_fold(chat, block_idx, collapse)
  local buf = chat.buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local b = chat.blocks and chat.blocks[block_idx]
  if not is_foldable_message_block(chat, block_idx, b) then
    return false
  end
  local start_row = block_line(chat, block_idx)
  if not start_row then
    return false
  end

  if collapse then
    if b.collapsed then
      return false
    end
    local end_row = block_end_row(chat, block_idx)
    if end_row - start_row <= 1 then
      return false
    end
    local saved = vim.api.nvim_buf_get_lines(buf, start_row, end_row, false)
    local first_text = ""
    if b.kind == "user" then
      for i = 2, #saved do
        local stripped = vim.trim((saved[i]:gsub("^│%s?", "")))
        if stripped ~= "" then
          first_text = stripped
          break
        end
      end
      if first_text == "" then
        first_text = vim.trim((saved[1] or ""):gsub("^│%s?", ""))
      end
    else
      for _, l in ipairs(saved) do
        local t = vim.trim(l)
        if t ~= "" then
          first_text = t
          break
        end
      end
    end
    local avail = math.max(20, text_width() - 26)
    local preview = clip_line(first_text, avail)
    local summary_line
    if b.kind == "user" then
      summary_line = string.format("│ you: %s  [+%dL, za]", preview, #saved)
    elseif b.kind == "thought" then
      summary_line = string.format("  ▸ thought: %s  [+%dL, za]", preview, #saved)
    else
      summary_line = string.format("  ▸ agent: %s  [+%dL, za]", preview, #saved)
    end

    b.saved_lines = saved
    b.collapsed = true
    with_modifiable(buf, function()
      vim.api.nvim_buf_set_lines(buf, start_row, end_row, false, { summary_line })
    end)
    hl_rows(buf, start_row, 1, b.kind == "user" and "AgentNvimUser" or "AgentNvimMeta")
    return true
  else
    if not b.collapsed or not b.saved_lines then
      return false
    end
    local saved = b.saved_lines
    b.saved_lines = nil
    b.collapsed = false
    with_modifiable(buf, function()
      vim.api.nvim_buf_set_lines(buf, start_row, start_row + 1, false, saved)
    end)
    if b.kind == "user" then
      hl_rows(buf, start_row, #saved, "AgentNvimUser")
    elseif b.kind == "agent" then
      M._render_agent_markdown(chat, block_idx)
    else
      hl_rows(buf, start_row, #saved, "AgentNvimMeta")
    end
    return true
  end
end

--- Toggle (or step via `action` = "open"|"close"|"full"|true|false|nil) the
--- fold under `row_0idx` — works on both tool calls (call or result line) and
--- user/agent conversation messages.
function M.toggle_fold(chat, row_0idx, action)
  if not chat or not vim.api.nvim_buf_is_valid(chat.buf) then
    return false
  end
  if row_0idx == nil then
    row_0idx = vim.api.nvim_win_get_cursor(0)[1] - 1
  end

  -- 1. Check tool calls first (cursor on ▸ call line, ◂ result line, or inside expanded body).
  for _, entry in pairs(chat.tool_lines or {}) do
    if entry.header_mark and entry.full_detail_lines and #entry.full_detail_lines > 0 then
      local hpos = vim.api.nvim_buf_get_extmark_by_id(chat.buf, NS, entry.header_mark, {})
      local hrow = hpos[1]
      local crow = nil
      if entry.call_mark then
        local cpos = vim.api.nvim_buf_get_extmark_by_id(chat.buf, NS, entry.call_mark, {})
        crow = cpos[1]
      end
      if hrow then
        local last_row = hrow + (entry.body_count or 0)
        if (row_0idx >= hrow and row_0idx <= last_row) or (crow ~= nil and row_0idx == crow) then
          local target = next_tool_fold_level(entry, action)
          return apply_tool_fold_level(chat, entry, target)
        end
      end
    end
  end

  -- 2. Check user / agent / thought message blocks.
  for i, b in ipairs(chat.blocks or {}) do
    if is_foldable_message_block(chat, i, b) then
      local start_row = block_line(chat, i)
      if start_row then
        local end_row = b.collapsed and (start_row + 1) or block_end_row(chat, i)
        if row_0idx >= start_row and row_0idx < end_row then
          local collapse
          if action == "open" or action == "full" or action == true then
            collapse = false
          elseif action == "close" or action == false then
            collapse = true
          else
            collapse = not b.collapsed
          end
          return apply_message_fold(chat, i, collapse)
        end
      end
    end
  end

  return false
end

--- Backwards-compatible alias for `M.toggle_fold`.
function M.toggle_tool_fold(chat, row_0idx, force_expand)
  local action = force_expand
  if force_expand == true then
    action = "open"
  elseif force_expand == false then
    action = false
  end
  return M.toggle_fold(chat, row_0idx, action)
end

--- Expand (`expand = true`) or collapse (`expand = false`) all tool calls and
--- multi-line user/agent messages in `chat`.
function M.set_all_folds(chat, expand)
  if not chat or not vim.api.nvim_buf_is_valid(chat.buf) then
    return 0
  end
  local items = {}
  for _, entry in pairs(chat.tool_lines or {}) do
    if entry.header_mark and entry.full_detail_lines and #entry.full_detail_lines > 0 then
      local pos = vim.api.nvim_buf_get_extmark_by_id(chat.buf, NS, entry.header_mark, {})
      if pos[1] then
        table.insert(items, { row = pos[1], kind = "tool", entry = entry })
      end
    end
  end
  for i, b in ipairs(chat.blocks or {}) do
    if is_foldable_message_block(chat, i, b) then
      local start_row = block_line(chat, i)
      if start_row then
        table.insert(items, { row = start_row, kind = "message", idx = i })
      end
    end
  end
  -- Process bottom-to-top so line indices stay stable.
  table.sort(items, function(a, b)
    return a.row > b.row
  end)
  local changed = 0
  for _, item in ipairs(items) do
    if item.kind == "tool" then
      if apply_tool_fold_level(chat, item.entry, expand and 2 or 0) then
        changed = changed + 1
      end
    else
      if apply_message_fold(chat, item.idx, not expand) then
        changed = changed + 1
      end
    end
  end
  return changed
end

--- Backwards-compatible alias for `M.set_all_folds`.
function M.set_all_tool_folds(chat, expand)
  return M.set_all_folds(chat, expand)
end

--- Render or update a tool_call card.
function M.render_tool_call(chat, update)
  M.end_stream(chat)
  if chat_opts(chat).tool_output ~= false then
    return render_tool_call_lines(chat, update)
  end

  local buf = chat.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local id = update.toolCallId
  if not id then
    return
  end

  chat.tool_lines = chat.tool_lines or {}
  local label = format_tool_label(chat, update)

  if not chat.tool_lines[id] then
    -- First sighting: append a single line above the prompt.
    -- Per CodeCompanion's rule, skip pure 'pending' renders to avoid flicker
    -- when an in_progress update is imminent. But we always render the first
    -- *non-pending* update.
    if (update.status or "pending") == "pending" then
      -- Stash data for when we do render.
      chat.tool_lines[id] = { line = nil, last_label = label, last_update = update }
      return
    end
    local row = M.insert_above_prompt(buf, { label }) or 0
    chat.tool_lines[id] = { line = row, last_label = label, last_update = update }
    M.add_block(chat, "tool", row)
  else
    local entry = chat.tool_lines[id]
    -- Merge new fields onto last_update so partial tool_call_update payloads
    -- preserve title/kind/etc.
    for k, v in pairs(update) do
      entry.last_update[k] = v
    end
    label = format_tool_label(chat, entry.last_update)
    if entry.line then
      M.replace_line(buf, entry.line, label)
    else
      -- Was deferred (pending stash): now render.
      local row = M.insert_above_prompt(buf, { label }) or 0
      entry.line = row
      M.add_block(chat, "tool", row)
    end
    entry.last_label = label
  end
end

--- Render a plan update as a checklist block above the prompt. The agent
--- always sends the *complete* plan list per ACP, so we replace the previous
--- block in place if we know its location.
function M.render_plan(chat, plan_entries)
  M.end_stream(chat)
  local buf = chat.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local header = use_emoji(chat) and "📋 Plan:" or "Plan:"
  local lines = { header }
  for _, e in ipairs(plan_entries or {}) do
    local mark = "○"
    if e.status == "completed" then
      mark = "●"
    elseif e.status == "in_progress" then
      mark = "◐"
    end
    table.insert(lines, "  " .. mark .. " " .. (e.content or ""))
  end
  if chat.plan_range then
    local s, e = chat.plan_range[1], chat.plan_range[2]
    with_modifiable(buf, function()
      vim.api.nvim_buf_set_lines(buf, s, e, false, lines)
    end)
    chat.plan_range = { s, s + #lines }
  else
    local row = M.insert_above_prompt(buf, lines) or 0
    chat.plan_range = { row, row + #lines }
  end
end

--- Render or clear the pending prompt queue block at the bottom of the transcript.
function M.render_queue(chat)
  local buf = chat.buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local queue = chat.pending_queue or {}

  -- Remove previous queue preview block if present.
  if chat.queue_mark_start and chat.queue_mark_end then
    local s = vim.api.nvim_buf_get_extmark_by_id(buf, NS, chat.queue_mark_start, {})
    local e = vim.api.nvim_buf_get_extmark_by_id(buf, NS, chat.queue_mark_end, {})
    pcall(vim.api.nvim_buf_del_extmark, buf, NS, chat.queue_mark_start)
    pcall(vim.api.nvim_buf_del_extmark, buf, NS, chat.queue_mark_end)
    chat.queue_mark_start = nil
    chat.queue_mark_end = nil
    if s[1] and e[1] and e[1] >= s[1] then
      with_modifiable(buf, function()
        pcall(vim.api.nvim_buf_set_lines, buf, s[1], math.min(e[1] + 1, prompt_start_index(buf)), false, {})
      end)
    end
  end

  if #queue == 0 then
    return
  end

  local lines = {}
  for i, item in ipairs(queue) do
    local badge = item.mode == "steer" and "[steering ↻]" or string.format("[queued #%d]", i)
    local preview = clip(item.text, 64)
    table.insert(lines, string.format("  %s %s", badge, preview))
  end

  local row = M.insert_above_prompt(buf, lines)
  if row then
    hl_rows(buf, row, #lines, "AgentNvimMeta")
    chat.queue_mark_start = vim.api.nvim_buf_set_extmark(buf, NS, row, 0, { right_gravity = false })
    chat.queue_mark_end = vim.api.nvim_buf_set_extmark(buf, NS, row + #lines - 1, 0, { right_gravity = true })
  end
end

--- Append a user prompt line above the prompt marker, formatted as input echo.
--- Append the user's prompt as the opening content of the turn's card.
---
--- The turn card spans the whole exchange: its top rule is drawn here and its
--- bottom rule when the turn ends, so the agent's reply (reasoning, message,
--- tool cards) is framed together with the prompt that caused it.
---
--- The prompt itself is marked with a left gutter bar. That distinguishes it
--- from the agent's prose at a glance without adding separator lines, and the
--- bar sits at a fixed column so it survives a window resize.
function M.append_user_prompt(chat, text, opts)
  opts = opts or {}
  M.end_stream(chat)
  local buf = chat.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  -- Close any card left open by a previous turn.
  M.close_card(chat)
  insert_rule(chat)

  local gutter = chat_opts(chat).prompt_gutter
  if gutter == nil then
    gutter = "│"
  end
  local bar = gutter == "" and "" or (gutter .. " ")
  local label = opts.mode == "steer" and "you (steer ↻):" or "you:"
  local header = use_emoji(chat) and (" " .. label) or label
  local lines = { bar .. header }
  for _, t in ipairs(vim.split(text, "\n", { plain = true })) do
    table.insert(lines, bar .. t)
  end
  local row = M.insert_above_prompt(buf, lines)
  if row then
    hl_rows(buf, row, #lines, "AgentNvimUser")
    M.add_block(chat, "user", row)
  end
  -- The turn stays open until the turn-end event draws its closing rule.
  chat.open_card = { kind = "turn" }
end

--- Close the currently open section/card by drawing its bottom rule.
--- Safe to call when nothing is open.
function M.close_card(chat)
  if not chat.open_card then
    return false
  end
  chat.open_card = nil
  local ok, row = insert_rule(chat)
  if ok and row then
    M.add_block(chat, "card_bottom", row)
    return true
  end
  return false
end

--- Close the turn: draw the closing rule unless one is already the last line.
---
--- The turn's card may have been closed earlier (the first tool batch closes it
--- so the batch gets its own card), so this cannot rely on open_card — it has
--- to guarantee the turn ends with a rule regardless of what came last.
function M.end_turn(chat)
  chat.open_card = nil
  if chat.card then
    chat.card = nil
  end
  local ok, row = insert_rule(chat)
  if ok and row then
    M.add_block(chat, "turn_bottom", row)
    return true
  end
  return false
end

--- Append a status / system line.
function M.append_status(chat, text)
  M.end_stream(chat)
  local buf = chat.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local prefix = use_emoji(chat) and "ℹ " or ""
  local raw = tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  local parts = vim.split(raw, "\n", { plain = true })
  local out_lines = {}
  for i, part in ipairs(parts) do
    table.insert(out_lines, (i == 1 and prefix or "  ") .. part)
  end
  local row = M.insert_above_prompt(buf, out_lines)
  if row then
    hl_rows(buf, row, #out_lines, "AgentNvimMeta")
    M.add_block(chat, "status", row)
  end
end

--- Click handler for the chat tabs in the transcript winbar. Statusline click
--- items (`%N@...@`) can only call a global function. minwid is the chat id,
--- or 0 for the `+` (new chat) tab.
function _G.AgentNvimChatTabClick(minwid, _, button)
  if button ~= "l" then
    return
  end
  vim.schedule(function()
    local chat = require("agent-nvim.chat")
    if minwid == 0 then
      chat.new()
    else
      chat.switch(tostring(minwid))
    end
  end)
end

local WINBAR_HINTS = "CR/gf:file  gd:symbol  za/zR/zM:fold  i:input  q:hide"

--- Build the transcript winbar: one clickable tab per chat (the active one
--- highlighted), a `+` tab that starts a new chat, and key hints on the right
--- when the window is wide enough to fit them.
local function chat_winbar(win)
  local active = sessions.active()
  local parts = {}
  local width = 0
  for _, c in ipairs(sessions.list()) do
    if c then
      local label = " chat " .. c.id .. " "
      local hl = (active and c.id == active.id) and "AgentNvimChatTabSel" or "AgentNvimChatTab"
      local n = tonumber(c.id)
      if n then
        table.insert(parts, string.format("%%%d@v:lua.AgentNvimChatTabClick@%%#%s#%s%%X", n, hl, label))
      else
        table.insert(parts, string.format("%%#%s#%s", hl, label))
      end
      width = width + vim.fn.strdisplaywidth(label)
    end
  end
  table.insert(parts, "%0@v:lua.AgentNvimChatTabClick@%#AgentNvimChatTab# + %X")
  width = width + 3
  table.insert(parts, "%#AgentNvimChatTabFill#")
  local avail = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_width(win) or vim.o.columns
  if avail - width >= #WINBAR_HINTS + 2 then
    table.insert(parts, "%=%#Comment#" .. WINBAR_HINTS .. " %*")
  end
  return table.concat(parts, "")
end

--- Apply or clear chat-specific window options (`winbar`, `conceallevel`) on a
--- window depending on whether it currently displays an `acpchat` buffer.
function M.sync_window_chrome(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  local buf = vim.api.nvim_win_get_buf(win)
  if vim.bo[buf].filetype == "acpchat" then
    local chat = sessions.get(vim.b[buf].acp_chat_id) or sessions.active()
    util.set_window_role(win, "chat")
    pcall(vim.api.nvim_set_option_value, "winbar", chat_winbar(win), { win = win })
    pcall(vim.api.nvim_win_set_var, win, "agent_nvim_chat_winbar", true)
    M._apply_conceal(win, chat)
  else
    if util.window_role(win) == "chat" then
      util.set_window_role(win, nil)
    end
    local ok, ours = pcall(vim.api.nvim_win_get_var, win, "agent_nvim_chat_winbar")
    if ok and ours then
      pcall(vim.api.nvim_set_option_value, "winbar", "", { win = win })
      pcall(vim.api.nvim_set_option_value, "conceallevel", 0, { win = win })
      pcall(vim.api.nvim_win_del_var, win, "agent_nvim_chat_winbar")
    end
  end
end

local function is_floating(win)
  local cfg = vim.api.nvim_win_get_config(win)
  return cfg.relative ~= nil and cfg.relative ~= ""
end

--- The window in the current tabpage that shows a chat transcript, preferring
--- the one the chat UI last used. nil when there is none.
local function find_chat_window()
  local tab = vim.api.nvim_get_current_tabpage()
  local known = sessions.window()
  if
    known
    and vim.api.nvim_win_get_tabpage(known) == tab
    and vim.bo[vim.api.nvim_win_get_buf(known)].filetype == "acpchat"
  then
    return known
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if not is_floating(w) and vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "acpchat" then
      return w
    end
  end
  return nil
end

--- Split settings for the "split" layout, validated.
local function split_settings()
  local cfg = (require("agent-nvim").config.chat or {}).split or {}
  local position = SPLIT_POSITIONS[cfg.position] and cfg.position or "right"
  local size = tonumber(cfg.size) or 0.4
  if size <= 0 then
    size = 0.4
  end
  return position, size, (position == "right" or position == "left")
end

--- Open the transcript window by splitting the code window.
local function open_split_window(buf)
  local position, size, vertical = split_settings()
  local anchor = util.find_code_window()
  if not anchor then
    local cur = vim.api.nvim_get_current_win()
    if not util.is_protected_window(cur) and not is_floating(cur) then
      anchor = cur
    end
  end
  if not anchor then
    -- Fall back to the largest ordinary window in this tabpage.
    local best = 0
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if not is_floating(w) and not util.is_protected_window(w) then
        local area = vim.api.nvim_win_get_width(w) * vim.api.nvim_win_get_height(w)
        if area > best then
          anchor, best = w, area
        end
      end
    end
  end
  anchor = anchor or vim.api.nvim_get_current_win()

  local total = vertical and vim.api.nvim_win_get_width(anchor) or vim.api.nvim_win_get_height(anchor)
  local n = size < 1 and math.floor(total * size) or math.floor(size)
  local min, keep = vertical and 30 or 8, vertical and 20 or 5
  n = math.max(1, math.min(math.max(n, min), total - keep))

  local win_opts = { split = position, win = anchor }
  if vertical then
    win_opts.width = n
  else
    win_opts.height = n
  end
  return vim.api.nvim_open_win(buf, false, win_opts)
end

--- Window options for the transcript window in the "split" layout.
local function configure_split_window(win)
  local _, _, vertical = split_settings()
  local set = function(name, value)
    pcall(vim.api.nvim_set_option_value, name, value, { win = win })
  end
  set("winfixwidth", vertical)
  set("winfixheight", not vertical)
  set("number", false)
  set("relativenumber", false)
  set("signcolumn", "no")
end

local split_augroup = nil

--- In the "split" layout, closing the transcript window (e.g. `:q`) also
--- closes its composer so no orphaned input window is left in the column.
local function ensure_split_autocmds()
  if split_augroup then
    return
  end
  split_augroup = vim.api.nvim_create_augroup("agent_nvim_chat_split", { clear = true })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = split_augroup,
    callback = function(args)
      local closed = tonumber(args.match)
      if not closed or closed ~= sessions.state().win or M.layout() ~= "split" then
        return
      end
      vim.schedule(function()
        if sessions.window() then
          return
        end
        sessions.set_window(nil)
        local input = require("agent-nvim.chat.input")
        if input.is_visible() then
          input.hide()
        end
      end)
    end,
  })
end

--- Display the active chat's read-only transcript and open/focus the
--- terminal composer. In the "split" layout the transcript gets its own window
--- split off the code window, with the composer below it; in the "main" layout
--- it replaces the buffer in the main code window.
function M.show(opts)
  opts = opts or {}
  local active = sessions.active()
  if not active then
    return
  end
  sessions.clear_window()
  local split = M.layout() == "split"

  local main_win
  if split then
    ensure_split_autocmds()
    main_win = find_chat_window()
    if main_win then
      if vim.api.nvim_win_get_buf(main_win) ~= active.buf then
        vim.api.nvim_win_set_buf(main_win, active.buf)
      end
    else
      main_win = open_split_window(active.buf)
    end
    configure_split_window(main_win)
  else
    -- 1. Place the read-only transcript buffer in the main editor window.
    local existing_win = vim.fn.bufwinid(active.buf)
    if existing_win ~= -1 and vim.api.nvim_win_is_valid(existing_win) then
      main_win = existing_win
    else
      main_win = util.ensure_code_window(active.buf, { focus = false, allow_chat_window = true })
      vim.api.nvim_win_set_buf(main_win, active.buf)
    end
  end
  util.set_window_role(main_win, "chat")
  sessions.set_window(main_win)
  M.sync_window_chrome(main_win)

  -- Scroll transcript to latest output.
  local total = math.max(1, vim.api.nvim_buf_line_count(active.buf))
  pcall(vim.api.nvim_win_set_cursor, main_win, { total, 0 })

  -- 2. Open the composer: below the transcript in the split layout, otherwise
  -- in (or reusing NvChad's) bottom terminal slot.
  local input = require("agent-nvim.chat.input")
  input.show({ focus = opts.focus_input ~= false, anchor_win = split and main_win or nil })
end

--- Hide the chat UI, keeping the chat buffers and ACP sessions alive. The
--- "split" layout closes the transcript and composer windows; the "main"
--- layout closes the composer and restores the previous code buffer in the
--- main window.
function M.hide()
  local input = require("agent-nvim.chat.input")
  input.hide()

  local win = sessions.window()
  if M.layout() == "split" then
    win = win or find_chat_window()
    sessions.set_window(nil)
    if win and vim.api.nvim_win_is_valid(win) then
      local others = 0
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(vim.api.nvim_win_get_tabpage(win))) do
        if w ~= win and not is_floating(w) then
          others = others + 1
        end
      end
      if others > 0 then
        pcall(vim.api.nvim_win_close, win, true)
      else
        -- Last window in the tabpage: show a code buffer in it instead.
        local fallback = util.code_buf()
        if fallback and vim.api.nvim_buf_is_valid(fallback) and util.is_code_buf(fallback) then
          vim.api.nvim_win_set_buf(win, fallback)
          M.sync_window_chrome(win)
        end
      end
    end
    -- A transcript can also sit in an ordinary window (e.g. picked from the
    -- buffer list with `chat.listed = true`); put a code buffer back there too.
    local fallback = util.code_buf()
    if fallback and vim.api.nvim_buf_is_valid(fallback) and util.is_code_buf(fallback) then
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if not is_floating(w) and vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "acpchat" then
          vim.api.nvim_win_set_buf(w, fallback)
          M.sync_window_chrome(w)
        end
      end
    end
    local code_win = util.find_code_window()
    if code_win then
      vim.api.nvim_set_current_win(code_win)
    end
    return
  end

  if win and vim.api.nvim_win_is_valid(win) then
    local cur_buf = vim.api.nvim_win_get_buf(win)
    if vim.bo[cur_buf].filetype == "acpchat" then
      local fallback = util.code_buf()
      if fallback and fallback ~= cur_buf and vim.api.nvim_buf_is_valid(fallback) and util.is_code_buf(fallback) then
        util.set_window_role(win, nil)
        vim.api.nvim_win_set_buf(win, fallback)
        M.sync_window_chrome(win)
        vim.api.nvim_set_current_win(win)
      end
    end
  end
  sessions.set_window(nil)
end

--- Refresh the winbar of any window currently displaying a chat transcript.
function M.refresh_winbar()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(w) then
      local b = vim.api.nvim_win_get_buf(w)
      if vim.bo[b].filetype == "acpchat" then
        M.sync_window_chrome(w)
      end
    end
  end
end

--- Focus the bottom terminal composer window in Terminal mode.
function M.focus_prompt()
  local active = sessions.active()
  if not active then
    return
  end
  local input = require("agent-nvim.chat.input")
  if input.is_visible() then
    input.focus()
  end
end

function M.consume_prompt(_)
  return ""
end

function M.in_prompt_region(_)
  return false
end

M.NS = NS

return M
