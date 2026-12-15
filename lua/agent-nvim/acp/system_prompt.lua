--- Default system prompt guidance injected into ACP chat sessions.
---
--- Layers concise, Neovim-specific instructions on top of the underlying ACP
--- agent's base prompt (via `_goose/unstable/session/system-prompt/set` in
--- `append` mode by default, or `set` mode for full replacement, or standard
--- ACP `session/new.systemPrompt` when advertised).

local M = {}

M.DEFAULT_KEY = "agent-nvim"

--- Build the default Neovim guidance prompt reflecting current plugin config.
function M.default_prompt()
  local ok, plugin = pcall(require, "agent-nvim")
  local cfg = (ok and plugin.config) or {}
  local tcfg = cfg.tools or {}
  local read_limit = tcfg.read_limit or 100
  local search_limit = tcfg.search_limit or 50
  local review_edits = cfg.review_edits ~= false

  local review_line = review_edits
      and "- Edits to existing files (`edit_file`, overwriting `write_file`) may pause for user diff approval (`review_edits = true`); if rejected, ask the user or propose a revised edit. Brand-new files and `lsp_rename` apply directly."
    or "- Diff review is currently disabled (`review_edits = false`); `edit_file` and `write_file` apply immediately."

  return table.concat({
    "# Neovim Host Environment (agent-nvim)",
    "",
    "You are operating inside a live Neovim editor via the `agent-nvim` MCP server.",
    "",
    "## Buffer-First & Condensed Tools",
    "- File, search, and LSP tools operate on **live Neovim buffers** (including unsaved edits) and auto-open unbuffered files into Neovim.",
    string.format(
      "- Tool outputs are **condensed by default** (`read_file` returns %d lines, search/list/diagnostics cap at %d items, `run` head/tail truncates). Only pass larger `start_line`/`end_line`, `limit`, `max_lines`, or `verbose=true` when you actually need more context.",
      read_limit,
      search_limit
    ),
    "- Prefer `lsp_symbols`, `lsp_goto_definition`, `lsp_references`, and `diagnostics` over brute-force reading whole files.",
    "",
    "## Windows, Context & Ergonomics",
    "- Windows tagged `[chat]` and `[input]` are protected UI windows — never close or repurpose them.",
    "- `nvim_exec`, `nvim_eval`, and `lua_exec` target the active code window by default (`context='code'`); pass `path`/`buffer` when inspecting a specific file, or `context='current'` only when intentionally targeting the focused window.",
    "- `search` with `regex=true` uses Vim very-magic (`\\v`), so `|`, `()`, and `+` work like PCRE without backslashes.",
    "- When running builds or tests in a Neovim terminal (`terminal_open`), use `terminal_wait` (with `pattern`, `idle_ms`, or `timeout`) instead of manual `sleep` + `terminal_read` polling.",
    "- For code walkthroughs, onboarding explanations, or PR reviews, author all logical stops once and call `tour_start` when the user asks for a tour (or accepts one) so Neovim drives navigation (`]t`/`[t`), highlights, and inline annotations locally.",
    review_line,
  }, "\n")
end

--- Resolve the effective system prompt configuration for a new ACP session.
--- Returns `{ mode = "append"|"set", key = string, text = string }` or `nil`
--- when disabled (`mode == "off"` or `system_prompt == false`).
function M.resolve(cfg)
  cfg = cfg or {}
  local acp_cfg = cfg.acp or {}
  local sp = acp_cfg.system_prompt
  if sp == false then
    return nil
  end
  if type(sp) == "string" then
    return { mode = "append", key = M.DEFAULT_KEY, text = sp }
  end
  sp = type(sp) == "table" and sp or {}

  local mode = sp.mode or "append"
  if mode == "off" or mode == "none" then
    return nil
  end
  if mode ~= "append" and mode ~= "set" then
    mode = "append"
  end

  local parts = {}
  if sp.text ~= nil then
    local base = type(sp.text) == "function" and sp.text() or sp.text
    if type(base) == "string" and vim.trim(base) ~= "" then
      table.insert(parts, base)
    end
  else
    table.insert(parts, M.default_prompt())
  end

  if sp.extra ~= nil then
    local extra = type(sp.extra) == "function" and sp.extra() or sp.extra
    if type(extra) == "string" and vim.trim(extra) ~= "" then
      table.insert(parts, extra)
    end
  end

  local text = table.concat(parts, "\n\n")
  if text == "" then
    return nil
  end

  return {
    mode = mode,
    key = sp.key or M.DEFAULT_KEY,
    text = text,
  }
end

return M
