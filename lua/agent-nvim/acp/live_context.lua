--- Live editor context generator for ACP sessions.
---
--- Produces a compact, ephemeral snapshot of Neovim's live editing state
--- (active code buffer, cursor, Treesitter enclosing scope/function, LSP
--- clients & structural symbols, open buffers, diagnostics, git branch).
---
--- Kept intentionally separate from repo-authored `AGENTS.md` / `.goosehints`
--- and static `agent-nvim` host instructions by living in its own keyed
--- system-prompt slot (`key = "nvim-context"`), refreshed right before each turn
--- only when the snapshot actually changes.

local buffer_io = require("agent-nvim.buffer_io")
local util = require("agent-nvim.util")

local M = {}

M.KEY = "nvim-context"

local DEFAULTS = {
  enabled = true,
  max_buffers = 15,
  max_diagnostics = 10,
  max_symbols = 25,
  include_lsp = true,
  include_treesitter = true,
}

local FUNCTION_NODES = {
  function_declaration = true,
  function_definition = true,
  function_item = true,
  method_definition = true,
  method_declaration = true,
  arrow_function = true,
  lambda_expression = true,
  fn_item = true,
  impl_item = true,
  class_definition = true,
  class_declaration = true,
  struct_item = true,
}

local SYMBOL_KINDS = {
  [2] = "Module",
  [3] = "Namespace",
  [5] = "Class",
  [6] = "Method",
  [9] = "Constructor",
  [10] = "Enum",
  [11] = "Interface",
  [12] = "Function",
  [14] = "Constant",
  [23] = "Struct",
}

-- Lightweight caches so building live context never stalls turn dispatch.
local git_cache = { cwd = nil, branch = nil, ts = 0 }
local sym_cache = {} -- bufnr -> { tick = int, lines = string[] }

function M.cfg(override)
  local ok, plugin = pcall(require, "agent-nvim")
  local user = (ok and plugin.config and plugin.config.acp and plugin.config.acp.live_context) or nil
  if user == false then
    return vim.tbl_extend("force", DEFAULTS, { enabled = false }, override or {})
  end
  local base = vim.tbl_extend("force", DEFAULTS, type(user) == "table" and user or {})
  return vim.tbl_extend("force", base, override or {})
end

local function get_git_branch(cwd)
  local uv = vim.uv or vim.loop
  local now = uv.now()
  if git_cache.cwd == cwd and (now - git_cache.ts) < 5000 then
    return git_cache.branch
  end
  local res = vim
    .system({ "git", "rev-parse", "--abbrev-ref", "HEAD" }, { text = true, cwd = cwd, timeout = 800 })
    :wait()
  local branch = (res.code == 0 and res.stdout) and vim.trim(res.stdout) or nil
  if branch == "" then
    branch = nil
  end
  git_cache = { cwd = cwd, branch = branch, ts = now }
  return branch
end

local function get_treesitter_scope(bufnr, line_1idx, col_0idx)
  local ok, node = pcall(vim.treesitter.get_node, {
    bufnr = bufnr,
    pos = { math.max(0, line_1idx - 1), math.max(0, col_0idx) },
  })
  if not ok or not node then
    return nil, nil
  end

  local chain = {}
  local enclosing_sig = nil
  local cur = node
  local depth = 0
  while cur and depth < 12 do
    local t = cur:type()
    table.insert(chain, 1, t)
    if not enclosing_sig and FUNCTION_NODES[t] then
      local s_row, _, e_row, _ = cur:range()
      local first_line = vim.api.nvim_buf_get_lines(bufnr, s_row, s_row + 1, false)[1] or ""
      first_line = vim.trim(first_line)
      if #first_line > 100 then
        first_line = first_line:sub(1, 100) .. "…"
      end
      enclosing_sig = string.format("%s (L%d-%d): %s", t, s_row + 1, e_row + 1, first_line)
    end
    cur = cur:parent()
    depth = depth + 1
  end

  return enclosing_sig, table.concat(chain, " > ")
end

local function flatten_structural_symbols(symbols, parent, out, max_symbols)
  for _, sym in ipairs(symbols or {}) do
    if #out >= max_symbols then
      return
    end
    local kind = SYMBOL_KINDS[sym.kind]
    if kind then
      local name = parent and (parent .. "." .. sym.name) or sym.name
      local range = sym.range or (sym.location and sym.location.range)
      local s_line = range and (range.start.line + 1) or 0
      local e_line = range and (range["end"].line + 1) or s_line
      local span = e_line > s_line and string.format("L%d-%d", s_line, e_line) or string.format("L%d", s_line)
      table.insert(out, string.format("- %s `%s` (%s)", kind, name, span))
    end
    if sym.children and #out < max_symbols then
      flatten_structural_symbols(sym.children, sym.name, out, max_symbols)
    end
  end
end

local function get_cached_symbols(bufnr, max_symbols)
  local clients = vim.lsp.get_clients({ bufnr = bufnr })
  if #clients == 0 then
    return {}
  end

  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local cached = sym_cache[bufnr]
  if cached and cached.tick == tick and cached.max == max_symbols then
    return cached.lines
  end

  local params = { textDocument = vim.lsp.util.make_text_document_params(bufnr) }
  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/documentSymbol", params, 600)
  local out = {}
  if results then
    for _, sr in pairs(results) do
      if sr.result then
        flatten_structural_symbols(sr.result, nil, out, max_symbols)
      end
    end
  end

  sym_cache[bufnr] = { tick = tick, max = max_symbols, lines = out }
  return out
end

local function get_open_buffers_summary(active_buf, max_buffers)
  local items = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.bo[b].buflisted and util.is_code_buf(b) then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= "" then
        local rel = buffer_io.rel_path(name)
        local loaded = vim.api.nvim_buf_is_loaded(b)
        local lcount = loaded and vim.api.nvim_buf_line_count(b) or 0
        local mark = b == active_buf and "*" or ""
        local mod = vim.bo[b].modified and " [+]" or ""
        local ft = vim.bo[b].filetype
        local ft_str = (ft and ft ~= "") and (", " .. ft) or ""
        table.insert(items, string.format("- #%d%s%s %s (%dL%s)", b, mark, mod, rel, lcount, ft_str))
      end
    end
  end
  if #items <= max_buffers then
    return items
  end
  local sliced = vim.list_slice(items, 1, max_buffers)
  table.insert(sliced, string.format("- … (+%d more open buffers)", #items - max_buffers))
  return sliced
end

local function get_diagnostics_summary(active_buf, max_diagnostics)
  local all = vim.diagnostic.get(nil)
  if #all == 0 then
    return nil, {}
  end

  local counts = { 0, 0, 0, 0 }
  for _, d in ipairs(all) do
    if d.severity and counts[d.severity] ~= nil then
      counts[d.severity] = counts[d.severity] + 1
    end
  end

  -- Prioritize active buffer first, then severity (ERROR < WARN < INFO < HINT), then line.
  table.sort(all, function(a, b)
    local a_act = (a.bufnr == active_buf) and 0 or 1
    local b_act = (b.bufnr == active_buf) and 0 or 1
    if a_act ~= b_act then
      return a_act < b_act
    end
    if (a.severity or 4) ~= (b.severity or 4) then
      return (a.severity or 4) < (b.severity or 4)
    end
    return (a.lnum or 0) < (b.lnum or 0)
  end)

  local sev_tag = { "E", "W", "I", "H" }
  local lines = {}
  for i = 1, math.min(#all, max_diagnostics) do
    local d = all[i]
    local file = (d.bufnr and vim.api.nvim_buf_is_valid(d.bufnr))
        and buffer_io.rel_path(vim.api.nvim_buf_get_name(d.bufnr))
      or "?"
    local src = (d.source and d.source ~= "") and (" [" .. d.source .. "]") or ""
    local msg = (d.message or ""):gsub("%s+", " ")
    if #msg > 120 then
      msg = msg:sub(1, 120) .. "…"
    end
    table.insert(
      lines,
      string.format("- %s %s:%d:%d%s %s", sev_tag[d.severity] or "?", file, d.lnum + 1, d.col + 1, src, msg)
    )
  end
  if #all > max_diagnostics then
    table.insert(lines, string.format("- … (+%d more diagnostics)", #all - max_diagnostics))
  end

  local summary = string.format("%dE %dW %dI %dH (%d total)", counts[1], counts[2], counts[3], counts[4], #all)
  return summary, lines
end

--- Build a compact markdown snapshot of Neovim's live editor context.
--- Safe to call from any window (never steals focus; targets tracked code buffer).
function M.build(opts)
  local cfg = M.cfg(opts)
  local cwd = buffer_io.get_workspace()
  local branch = get_git_branch(cwd)

  local sections = {
    "# Live Neovim Context",
    string.format("- Workspace: `%s`%s", cwd, branch and (" (git: `" .. branch .. "`)") or ""),
  }

  local ok_tour, tour = pcall(require, "agent-nvim.tour")
  local tstatus = ok_tour and tour.status and tour.status() or nil
  if tstatus and tstatus.stop then
    local st = tstatus.stop
    local range = (st.end_line and st.end_line > st.start_line)
        and string.format("%s:%d-%d", st.file, st.start_line, st.end_line)
      or string.format("%s:%d", st.file, st.start_line)
    table.insert(
      sections,
      string.format(
        "- Active tour: '%s' — Stop %d/%d: %s (`%s`)",
        tstatus.title,
        tstatus.index,
        tstatus.total,
        st.title,
        range
      )
    )
  end

  local buf, line, col = util.code_cursor()
  if buf and vim.api.nvim_buf_is_valid(buf) and util.is_code_buf(buf) then
    local name = vim.api.nvim_buf_get_name(buf)
    local rel = name ~= "" and buffer_io.rel_path(name) or "[No Name]"
    local loaded = vim.api.nvim_buf_is_loaded(buf)
    local total = loaded and vim.api.nvim_buf_line_count(buf) or 0
    local ft = vim.bo[buf].filetype
    local flags = {}
    if vim.bo[buf].modified then
      table.insert(flags, "modified")
    end
    if ft and ft ~= "" then
      table.insert(flags, ft)
    end
    local flag_str = #flags > 0 and (" [" .. table.concat(flags, ", ") .. "]") or ""
    table.insert(
      sections,
      string.format("- Active buffer: `%s` (#%d, %dL)%s at L%d:%d", rel, buf, total, flag_str, line, col + 1)
    )

    if cfg.include_treesitter and loaded then
      local enclosing, chain = get_treesitter_scope(buf, line, col)
      if enclosing then
        table.insert(sections, "- Enclosing scope: " .. enclosing)
      elseif chain and chain ~= "" then
        table.insert(sections, "- Syntax scope: `" .. chain .. "`")
      end
    end

    if cfg.include_lsp and loaded then
      local clients = vim.lsp.get_clients({ bufnr = buf })
      if #clients > 0 then
        local cnames = {}
        for _, c in ipairs(clients) do
          table.insert(cnames, c.name)
        end
        table.insert(sections, "- LSP clients: " .. table.concat(cnames, ", "))
        local syms = get_cached_symbols(buf, cfg.max_symbols)
        if #syms > 0 then
          table.insert(sections, "")
          table.insert(sections, "## Active File Outline")
          vim.list_extend(sections, syms)
        end
      end
    end
  end

  local open_bufs = get_open_buffers_summary(buf, cfg.max_buffers)
  if #open_bufs > 0 then
    table.insert(sections, "")
    table.insert(sections, "## Open Buffers")
    vim.list_extend(sections, open_bufs)
  end

  local diag_summary, diag_lines = get_diagnostics_summary(buf, cfg.max_diagnostics)
  if diag_summary then
    table.insert(sections, "")
    table.insert(sections, "## Diagnostics (" .. diag_summary .. ")")
    vim.list_extend(sections, diag_lines)
  end

  return table.concat(sections, "\n")
end

--- Clear internal caches (useful for tests).
function M.clear_cache()
  git_cache = { cwd = nil, branch = nil, ts = 0 }
  sym_cache = {}
end

return M
