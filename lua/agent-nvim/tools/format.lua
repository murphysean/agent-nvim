--- Shared condensed-output formatting and truncation helpers for MCP tools.
---
--- Every tool defaults to compact, context-friendly plain text bounded by
--- `config.tools` limits, and expands only when the model explicitly requests
--- a larger range (`start_line`/`end_line`), higher `limit`/`max_lines`, or
--- `verbose = true`.

local M = {}

local DEFAULTS = {
  buflisted = true,
  read_limit = 100,
  list_limit = 100,
  search_limit = 50,
  exec_max_lines = 80,
  exec_max_bytes = 8192,
  max_line_chars = 160,
  hover_max_lines = 40,
}

function M.cfg()
  local ok, plugin = pcall(require, "agent-nvim")
  if ok and plugin.config and type(plugin.config.tools) == "table" then
    return vim.tbl_extend("force", DEFAULTS, plugin.config.tools)
  end
  return DEFAULTS
end

--- Clip a single line to `max_chars` unless `verbose` is true.
function M.clip_line(text, max_chars, verbose)
  text = tostring(text or "")
  if verbose then
    return text
  end
  local limit = max_chars or M.cfg().max_line_chars
  if #text > limit then
    return text:sub(1, limit) .. "…"
  end
  return text
end

--- Format a numbered buffer slice with condensed default windowing.
--- Honors:
---   - explicit `args.end_line`: reads `start_line..end_line`
---   - explicit `args.limit`: reads `start_line..(start_line + limit - 1)`
---   - `args.verbose == true` (with no range): reads through end of buffer
---   - default: caps at `config.tools.read_limit` lines
function M.format_buffer_read(bufnr, display_path, args)
  args = args or {}
  local cfg = M.cfg()
  local total = vim.api.nvim_buf_line_count(bufnr)
  local uv = vim.uv or vim.loop
  local buf_name = vim.api.nvim_buf_get_name(bufnr)
  local on_disk = (buf_name ~= "") and (uv.fs_stat(buf_name) ~= nil)

  local flags = {}
  if vim.bo[bufnr].modified then
    table.insert(flags, "modified")
  end
  if buf_name ~= "" and not on_disk then
    table.insert(flags, "unsaved")
  end
  local flag_str = #flags > 0 and (" [" .. table.concat(flags, ", ") .. "]") or ""

  if total == 0 then
    return string.format("%s (empty, 0 lines)%s", display_path, flag_str)
  end

  local start_line = math.max(1, args.start_line or 1)
  if start_line > total then
    return string.format("%s: start_line %d exceeds total lines (%d)%s", display_path, start_line, total, flag_str)
  end

  local end_line
  if args.end_line then
    end_line = math.min(total, math.max(start_line, args.end_line))
  elseif args.limit then
    end_line = math.min(total, start_line + math.max(1, args.limit) - 1)
  elseif args.verbose then
    end_line = total
  else
    end_line = math.min(total, start_line + math.max(1, cfg.read_limit) - 1)
  end

  local raw_lines = vim.api.nvim_buf_get_lines(bufnr, start_line - 1, end_line, false)
  local out = {
    string.format("%s:%d-%d of %d%s", display_path, start_line, end_line, total, flag_str),
  }

  local line_char_cap = args.verbose and nil or 500
  for i, line in ipairs(raw_lines) do
    local lnum = start_line + i - 1
    local rendered = line_char_cap and M.clip_line(line, line_char_cap, false) or line
    table.insert(out, string.format("%d: %s", lnum, rendered))
  end

  if end_line < total then
    local remaining = total - end_line
    table.insert(
      out,
      string.format("… (%d more lines; pass start_line=%d or end_line/limit to read more)", remaining, end_line + 1)
    )
  end

  return table.concat(out, "\n")
end

--- Slice `lines` (already formatted 1-per-item strings) to `limit` unless
--- `verbose == true` (with no explicit `limit`), appending a concise footer.
function M.join_capped(lines, opts)
  opts = opts or {}
  local total = #lines
  if total == 0 then
    return opts.empty or "(none)"
  end

  local limit = opts.limit
  if not limit and not opts.verbose then
    limit = opts.default_limit or M.cfg().search_limit
  end

  local out = {}
  if opts.header then
    table.insert(out, opts.header)
  end

  if not limit or total <= limit then
    vim.list_extend(out, lines)
    return table.concat(out, "\n")
  end

  for i = 1, limit do
    table.insert(out, lines[i])
  end
  local more = total - limit
  local hint = opts.hint and ("; " .. opts.hint) or ""
  table.insert(out, string.format("… (%d more of %d%s)", more, total, hint))
  return table.concat(out, "\n")
end

--- Truncate multi-line command/execution output preserving both head and tail
--- (so test/compiler summaries at the bottom remain visible).
function M.truncate_output(text, opts)
  opts = opts or {}
  text = tostring(text or "")
  if text == "" then
    return opts.empty or "(no output)"
  end
  if opts.verbose then
    return text
  end

  local cfg = M.cfg()
  local max_lines = opts.max_lines or cfg.exec_max_lines
  local max_bytes = opts.max_bytes or cfg.exec_max_bytes

  local lines = vim.split(text, "\n", { plain = true })
  -- Drop trailing empty line from trailing newline so count is accurate.
  if #lines > 1 and lines[#lines] == "" then
    table.remove(lines)
  end

  if #lines > max_lines then
    local head_count = math.max(5, math.floor(max_lines * 0.35))
    local tail_count = math.max(5, max_lines - head_count)
    local omitted = #lines - head_count - tail_count
    if omitted > 0 then
      local sliced = {}
      for i = 1, head_count do
        table.insert(sliced, M.clip_line(lines[i], 400, false))
      end
      table.insert(
        sliced,
        string.format("… (%d lines omitted; pass max_lines or verbose=true for full output) …", omitted)
      )
      for i = #lines - tail_count + 1, #lines do
        table.insert(sliced, M.clip_line(lines[i], 400, false))
      end
      text = table.concat(sliced, "\n")
    end
  end

  if #text > max_bytes then
    local half = math.floor(max_bytes / 2)
    local omitted_bytes = #text - (half * 2)
    if omitted_bytes > 0 then
      text = text:sub(1, half)
        .. string.format("\n… (%d bytes omitted; pass verbose=true for full output) …\n", omitted_bytes)
        .. text:sub(#text - half + 1)
    end
  end

  return text
end

return M
