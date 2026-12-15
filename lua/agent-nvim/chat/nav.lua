--- Goto-file and goto-function/symbol navigation from the read-only chat
--- transcript buffer (`gf`, `gF`, `gd`, `<CR>`).
---
--- Supports:
---   - `path/to/file.ext:42:5`, `path/to/file.ext:42-80`, `path/to/file.ext#L42`
---   - Markdown links `[label](file:///abs/path#L42)` or `[label](rel/path:42)`
---   - Tool-call card lines `▸ read_file (path: lua/foo.lua, lines: 12-40)`
---   - Bare filenames (`init.lua`, `buffer_io.lua`) matched against open
---     buffers or unique workspace files
---   - Function / method / type symbols (`M.setup`, `ensure_buffer`, etc.) via
---     LSP `workspace/symbol` with a fast workspace definition-pattern fallback.

local uv = vim.uv or vim.loop
local buffer_io = require("agent-nvim.buffer_io")
local util = require("agent-nvim.util")

local M = {}

local DEFINITION_PATTERNS = {
  -- Lua
  function(sym)
    return "function%s+[%w_%.:]*" .. sym .. "%s*%("
  end,
  function(sym)
    return sym .. "%s*=%s*function%s*%("
  end,
  -- Rust / Go / Python / JS / TS / C
  function(sym)
    return "fn%s+" .. sym .. "%s*[<(]"
  end,
  function(sym)
    return "func%s+%(?[^)]*%)?%s*" .. sym .. "%s*%("
  end,
  function(sym)
    return "def%s+" .. sym .. "%s*%("
  end,
  function(sym)
    return "class%s+" .. sym .. "%f[^%w_]"
  end,
  function(sym)
    return "struct%s+" .. sym .. "%f[^%w_]"
  end,
  function(sym)
    return "interface%s+" .. sym .. "%f[^%w_]"
  end,
}

local function jump_to(filepath, line, col)
  local bufnr, err = buffer_io.ensure_buffer(filepath, { display_path = filepath })
  if not bufnr then
    vim.notify("acp-chat: " .. tostring(err), vim.log.levels.WARN)
    return false
  end
  -- Record jumplist mark in the current window so `<C-o>` returns directly to
  -- the chat transcript line! In the "split" layout the file opens in the code
  -- window and the transcript stays visible; in the "main" layout it replaces
  -- the transcript in the main window.
  pcall(vim.cmd, "normal! m'")
  local main_layout = require("agent-nvim.chat.ui").layout() == "main"
  local win = util.show_buffer_in_code_window(
    bufnr,
    line or 1,
    math.max(0, (col or 1) - 1),
    { focus = true, allow_chat_window = main_layout }
  )
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_call(win, function()
      pcall(vim.cmd, "normal! zz")
    end)
  end
  return true
end

--- Parse a raw target string like `file:///a/b.lua#L12-L20` or `lua/foo.lua:42:5`
--- into `(clean_path, line_or_nil, col_or_nil)`.
function M.parse_location(raw)
  if not raw or raw == "" then
    return nil
  end
  local s = vim.trim(raw)
  -- Strip surrounding quotes, backticks, angle brackets, punctuation.
  s = s:gsub("^[`'\"<(]+", ""):gsub("[`'\">),.;:]+$", "")
  if s:sub(1, 7) == "file://" then
    s = vim.uri_to_fname(s:gsub("#.*$", "")) .. (s:match("(#.*)$") or "")
  end

  local line, col
  -- Anchor suffix `#L42` or `#L42-L50` or `#42`
  local base, anchor_line = s:match("^(.-)#L?(%d+)[%-L%d]*$")
  if base and anchor_line then
    s = base
    line = tonumber(anchor_line)
  end

  -- Colon suffix `path:42:5` or `path:42-80` or `path:42`
  local p1, l1, c1 = s:match("^(.+):(%d+):(%d+)$")
  if p1 then
    s = p1
    line = tonumber(l1)
    col = tonumber(c1)
  else
    local p2, l2 = s:match("^(.+):(%d+)[%-%d]*$")
    if p2 then
      s = p2
      line = tonumber(l2)
    end
  end

  if s == "" then
    return nil
  end
  return s, line, col
end

--- Resolve a candidate path string to an existing workspace file or open buffer.
local function resolve_existing_file(candidate)
  if not candidate or candidate == "" then
    return nil
  end
  local resolved = buffer_io.resolve_path(candidate, { allow_outside = true })
  if resolved then
    if buffer_io.find_open_buffer(resolved) then
      return resolved
    end
    local st = uv.fs_stat(resolved)
    if st and st.type == "file" then
      return resolved
    end
  end

  -- Bare basename fallback: check open buffers first, then workspace findfile.
  if not candidate:find("/", 1, true) and candidate:find("%.", 1, true) then
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(b) and util.is_code_buf(b) then
        local name = vim.api.nvim_buf_get_name(b)
        if vim.fn.fnamemodify(name, ":t") == candidate then
          return name
        end
      end
    end
    local found = vim.fn.findfile(candidate, buffer_io.get_workspace() .. "/**4")
    if found and found ~= "" then
      return vim.fn.fnamemodify(found, ":p")
    end
  end

  return nil
end

--- Extract candidate location around `(line_text, col_0idx)`.
local function extract_file_target(line_text, col_0idx)
  local col1 = col_0idx + 1

  -- 1. Markdown link `[label](target)` spanning cursor (or anywhere on line if single).
  local search_from = 1
  while true do
    local ms, me, _, target = line_text:find("%[(.-)%]%(([^)%s]+)%)", search_from)
    if not ms then
      break
    end
    if col1 >= ms and col1 <= me then
      local p, l, c = M.parse_location(target)
      local resolved = resolve_existing_file(p)
      if resolved then
        return resolved, l, c
      end
    end
    search_from = me + 1
  end

  -- 2. Token directly under cursor (allowing path chars + `:line:col` + `#Lline`).
  local left = col1
  while left > 1 and line_text:sub(left - 1, left - 1):match("[%w%._%-%/~:#]") do
    left = left - 1
  end
  local right = col1
  while right <= #line_text and line_text:sub(right, right):match("[%w%._%-%/~:#]") do
    right = right + 1
  end
  local token = line_text:sub(left, right - 1)
  if token ~= "" then
    local p, l, c = M.parse_location(token)
    local resolved = resolve_existing_file(p)
    if resolved then
      if not l then
        l = tonumber(line_text:match("lines?:%s*(%d+)"))
          or tonumber(line_text:match("at line (%d+)"))
          or tonumber(line_text:match("%(L(%d+)"))
      end
      return resolved, l, c
    end
  end

  -- 3. Tool-call card / structured summary on the current line:
  --    e.g. `▸ read_file (path: lua/agent-nvim/init.lua, lines: 12-40)`
  --    or `Edited lua/foo.lua at line 42`
  local card_path = line_text:match("path:%s*([^,%)]+)") or line_text:match("file:%s*([^,%)]+)")
  if card_path then
    local p, l, c = M.parse_location(card_path)
    local resolved = resolve_existing_file(p)
    if resolved then
      l = l or tonumber(line_text:match("lines?:%s*(%d+)"))
      return resolved, l, c
    end
  end

  -- 4. Scan any path-like token on the current line as a convenience when
  --    pressing `<CR>` on a card/bullet line.
  for cand in line_text:gmatch("[%w%._%-%/~]+/[%w%._%-%/:]+") do
    local p, l, c = M.parse_location(cand)
    local resolved = resolve_existing_file(p)
    if resolved then
      l = l or tonumber(line_text:match("lines?:%s*(%d+)")) or tonumber(line_text:match("at line (%d+)"))
      return resolved, l, c
    end
  end

  return nil
end

local function extract_symbol_token(line_text, col_0idx)
  local col1 = col_0idx + 1
  local left = col1
  while left > 1 and line_text:sub(left - 1, left - 1):match("[%w_%.:]") do
    left = left - 1
  end
  local right = col1
  while right <= #line_text and line_text:sub(right, right):match("[%w_%.:]") do
    right = right + 1
  end
  local tok = line_text:sub(left, right - 1):gsub("^[%.:]+", ""):gsub("[%.:]+$", "")
  if tok == "" or tok:match("^%d+$") then
    return nil
  end
  return tok
end

--- Jump to a function/method/type symbol under the cursor (`gd`).
function M.goto_symbol_under_cursor(win)
  win = win or vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_get_buf(win)
  local cur = vim.api.nvim_win_get_cursor(win)
  local line_text = vim.api.nvim_buf_get_lines(buf, cur[1] - 1, cur[1], false)[1] or ""
  local full_sym = extract_symbol_token(line_text, cur[2])
  if not full_sym then
    vim.notify("acp-chat: no symbol under cursor", vim.log.levels.WARN)
    return false
  end

  local short_sym = full_sym:match("([^%.:]+)$") or full_sym

  -- 1. Try LSP `workspace/symbol` if any LSP client is active.
  local clients = vim.lsp.get_clients()
  if #clients > 0 then
    local lsp_buf = util.code_buf()
    if #vim.lsp.get_clients({ bufnr = lsp_buf }) == 0 then
      for b in pairs(clients[1].attached_buffers or {}) do
        if vim.api.nvim_buf_is_valid(b) then
          lsp_buf = b
          break
        end
      end
    end
    local results = vim.lsp.buf_request_sync(lsp_buf, "workspace/symbol", { query = short_sym }, 2500)
    if results then
      local best = nil
      for _, sr in pairs(results) do
        for _, sym in ipairs(sr.result or {}) do
          local loc = sym.location
          if loc and loc.uri and loc.range then
            local fname = vim.uri_to_fname(loc.uri)
            local entry = {
              file = fname,
              line = loc.range.start.line + 1,
              col = loc.range.start.character + 1,
              exact = (sym.name == full_sym or sym.name == short_sym or sym.name:match(
                "%." .. vim.pesc(short_sym) .. "$"
              ) ~= nil),
            }
            if entry.exact then
              best = entry
              break
            end
            best = best or entry
          end
        end
        if best and best.exact then
          break
        end
      end
      if best then
        return jump_to(best.file, best.line, best.col)
      end
    end
  end

  -- 2. Fallback: search workspace files (and open modified buffers) for a
  --    function/class/struct/method definition of `short_sym`.
  local hits = buffer_io.search_workspace({
    pattern = short_sym,
    search_dir = buffer_io.get_workspace(),
    ignore_case = false,
  })
  local escaped = vim.pesc(short_sym)
  local def_match = nil
  local first_hit = nil
  for _, h in ipairs(hits) do
    local abs = buffer_io.resolve_path(h.file, { allow_outside = true })
    if abs then
      first_hit = first_hit or { file = abs, line = h.line }
      for _, pat_fn in ipairs(DEFINITION_PATTERNS) do
        if h.text:match(pat_fn(escaped)) then
          def_match = { file = abs, line = h.line }
          break
        end
      end
      if def_match then
        break
      end
    end
  end

  local chosen = def_match or first_hit
  if chosen then
    return jump_to(chosen.file, chosen.line, 1)
  end

  vim.notify("acp-chat: definition not found for '" .. full_sym .. "'", vim.log.levels.WARN)
  return false
end

--- Jump to file (and line/col) under cursor (`gf`, `gF`), optionally falling
--- back to symbol lookup when `opts.fallback_symbol == true` (used on `<CR>`).
function M.goto_under_cursor(opts)
  opts = opts or {}
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_get_buf(win)
  local cur = vim.api.nvim_win_get_cursor(win)
  local line_text = vim.api.nvim_buf_get_lines(buf, cur[1] - 1, cur[1], false)[1] or ""

  local filepath, line, col = extract_file_target(line_text, cur[2])
  if filepath then
    return jump_to(filepath, line, col)
  end

  if opts.fallback_symbol then
    return M.goto_symbol_under_cursor(win)
  end

  vim.notify("acp-chat: no file path found under cursor", vim.log.levels.WARN)
  return false
end

return M
