--- Unified buffer-first file & workspace I/O for MCP and ACP tools.
---
--- Core invariants:
---   1. Always check open Neovim buffers FIRST (exact canonical & symlink-resolved
---      path match across `nvim_list_bufs()`), including unsaved buffers that do
---      not exist on disk yet.
---   2. When a requested file is not open in any buffer, open and load it into a
---      Neovim buffer (`bufadd` + `bufload`, honoring `config.tools.buflisted`)
---      so subsequent reads, edits, Treesitter, and LSP operate on live buffer
---      state rather than raw disk.
---   3. Apply partial edits via surgical line-range splicing so extmarks, folds,
---      signs, and marks outside the edited hunk are preserved.

local uv = vim.uv or vim.loop

local M = {}

function M.get_workspace()
  return vim.fn.getcwd()
end

local function strip_trailing_slash(p)
  if p and #p > 1 and p:sub(-1) == "/" then
    return p:sub(1, -2)
  end
  return p
end

--- Normalize a path to an absolute clean path without resolving symlinks, plus
--- its symlink-resolved realpath.
function M.normalize_paths(input_path, base_dir)
  base_dir = strip_trailing_slash(base_dir or M.get_workspace())
  local raw
  if input_path:sub(1, 1) == "/" then
    raw = input_path
  else
    raw = base_dir .. "/" .. input_path
  end
  local abs = strip_trailing_slash(vim.fn.fnamemodify(raw, ":p"))
  local real = strip_trailing_slash(vim.fn.resolve(abs))
  return abs, real
end

local function is_within(path, root)
  root = strip_trailing_slash(root)
  if path == root then
    return true
  end
  return path:sub(1, #root + 1) == (root .. "/")
end

--- Resolve `input_path` relative to workspace.
--- opts.allow_outside (boolean): skip workspace containment check (used by ACP
--- fs/* and LSP jump results that may inspect dependencies/stdlib).
--- Returns resolved_path, err, abs_unresolved.
function M.resolve_path(input_path, opts)
  opts = opts or {}
  if type(input_path) ~= "string" or input_path == "" then
    return nil, "Missing file path"
  end
  local workspace = strip_trailing_slash(M.get_workspace())
  local ws_real = strip_trailing_slash(vim.fn.resolve(workspace))
  local abs, real = M.normalize_paths(input_path, workspace)

  if not opts.allow_outside then
    if not is_within(real, ws_real) and not is_within(abs, workspace) then
      return nil, string.format("Path '%s' is outside the workspace (%s)", input_path, workspace)
    end
  end

  return real, nil, abs
end

--- Return a short workspace-relative path when `filepath` is inside workspace,
--- otherwise the absolute path.
function M.rel_path(filepath)
  if not filepath or filepath == "" then
    return "[No Name]"
  end
  local workspace = strip_trailing_slash(M.get_workspace())
  local ws_real = strip_trailing_slash(vim.fn.resolve(workspace))
  local abs = strip_trailing_slash(vim.fn.fnamemodify(filepath, ":p"))
  local real = strip_trailing_slash(vim.fn.resolve(abs))

  if abs == workspace or real == ws_real then
    return "."
  end
  if is_within(abs, workspace) then
    return abs:sub(#workspace + 2)
  end
  if is_within(real, ws_real) then
    return real:sub(#ws_real + 2)
  end
  return filepath
end

--- Find an existing valid buffer matching `filepath` (exact normalized or
--- symlink-resolved match, never Vim substring/pattern matching).
--- Prefers loaded buffers if somehow duplicates exist.
function M.find_open_buffer(filepath)
  if not filepath or filepath == "" then
    return nil
  end
  local target_abs, target_real = M.normalize_paths(filepath)
  local fallback = nil

  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= "" then
        local b_abs = strip_trailing_slash(vim.fn.fnamemodify(name, ":p"))
        if b_abs == target_abs or b_abs == target_real then
          if vim.api.nvim_buf_is_loaded(b) then
            return b
          end
          fallback = fallback or b
        else
          local b_real = strip_trailing_slash(vim.fn.resolve(b_abs))
          if b_real == target_real or b_real == target_abs then
            if vim.api.nvim_buf_is_loaded(b) then
              return b
            end
            fallback = fallback or b
          end
        end
      end
    end
  end

  return fallback
end

local function default_buflisted()
  local ok, plugin = pcall(require, "agent-nvim")
  if ok and plugin.config and plugin.config.tools and plugin.config.tools.buflisted ~= nil then
    return plugin.config.tools.buflisted == true
  end
  return true
end

local function stat_mtime_key(stat)
  if not stat or not stat.mtime then
    return nil
  end
  return string.format("%d:%d:%d", stat.mtime.sec or 0, stat.mtime.nsec or 0, stat.size or 0)
end

local function refresh_unmodified_if_stale(bufnr, filepath, stat)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end
  if vim.bo[bufnr].modified or not stat or stat.type ~= "file" then
    return
  end
  local disk_key = stat_mtime_key(stat)
  local recorded = vim.b[bufnr].agent_nvim_disk_mtime
  if recorded == nil then
    -- Buffer was opened outside buffer_io (e.g. by the user); let Neovim's
    -- checktime detect any external change, and also compare against disk.
    pcall(vim.cmd, "silent! checktime " .. bufnr)
    if not vim.bo[bufnr].modified then
      local ok_f, disk_lines = pcall(vim.fn.readfile, filepath)
      if ok_f and type(disk_lines) == "table" then
        local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        local same = (#disk_lines == #buf_lines)
        if same then
          for i = 1, #disk_lines do
            if disk_lines[i] ~= buf_lines[i] then
              same = false
              break
            end
          end
        end
        if not same then
          pcall(vim.api.nvim_buf_call, bufnr, function()
            vim.cmd("silent! edit!")
          end)
        end
      end
    end
    vim.b[bufnr].agent_nvim_disk_mtime = disk_key
  elseif disk_key ~= recorded then
    pcall(vim.api.nvim_buf_call, bufnr, function()
      vim.cmd("silent! edit!")
    end)
    local after_stat = uv.fs_stat(filepath)
    vim.b[bufnr].agent_nvim_disk_mtime = stat_mtime_key(after_stat) or disk_key
  end
end

--- Ensure a loaded Neovim buffer exists for `filepath`.
---   1. If an open buffer already matches `filepath` (even an unsaved new buffer
---      not yet written to disk!), ensures it is loaded and refreshes from disk
---      if the buffer is unmodified and the file changed externally.
---   2. Otherwise verifies `filepath` on disk (unless `opts.create == true`),
---      adds it via `bufadd`, configures `buflisted`, and loads it via `bufload`.
--- Returns bufnr, err, meta ({ opened = bool, on_disk = bool, modified = bool }).
function M.ensure_buffer(filepath, opts)
  opts = opts or {}
  local stat = uv.fs_stat(filepath)
  if stat and stat.type == "directory" then
    return nil, "Path is a directory: " .. M.rel_path(filepath)
  end
  local on_disk = (stat ~= nil and stat.type == "file")

  local bufnr = M.find_open_buffer(filepath)
  if bufnr then
    if not vim.api.nvim_buf_is_loaded(bufnr) then
      vim.fn.bufload(bufnr)
      if on_disk then
        vim.b[bufnr].agent_nvim_disk_mtime = stat_mtime_key(stat)
      end
    elseif on_disk then
      refresh_unmodified_if_stale(bufnr, filepath, stat)
    end
    return bufnr, nil, {
      opened = false,
      on_disk = on_disk,
      modified = vim.bo[bufnr].modified,
    }
  end

  if not on_disk and not opts.create then
    return nil, "File not found: " .. (opts.display_path or M.rel_path(filepath))
  end

  local listed = opts.buflisted
  if listed == nil then
    listed = default_buflisted()
  end

  bufnr = vim.fn.bufadd(filepath)
  if bufnr <= 0 or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil, "Failed to open buffer for: " .. M.rel_path(filepath)
  end

  vim.bo[bufnr].buflisted = listed
  if listed and type(vim.t.bufs) == "table" and not vim.tbl_contains(vim.t.bufs, bufnr) then
    local tbufs = vim.t.bufs
    table.insert(tbufs, bufnr)
    vim.t.bufs = tbufs
    pcall(vim.cmd, "redrawtabline")
  end
  vim.fn.bufload(bufnr)
  if on_disk then
    vim.b[bufnr].agent_nvim_disk_mtime = stat_mtime_key(stat)
  end

  -- Ensure filetype detection runs on newly loaded buffers so Treesitter and
  -- configured LSP servers attach automatically.
  if vim.bo[bufnr].filetype == "" then
    local ft = vim.filetype.match({ buf = bufnr, filename = filepath })
    if ft and ft ~= "" then
      vim.bo[bufnr].filetype = ft
    end
  end

  return bufnr, nil, {
    opened = true,
    on_disk = on_disk,
    modified = vim.bo[bufnr].modified,
  }
end

--- Convert a raw content string into buffer lines without introducing phantom
--- trailing blank lines.
function M.string_to_lines(content)
  if content == "" then
    return {}
  elseif content == "\n" then
    return { "" }
  end
  if content:sub(-1) == "\n" then
    content = content:sub(1, -2)
  end
  return vim.split(content, "\n", { plain = true })
end

local function line_of_offset(content, byte_pos)
  local count = 1
  for i = 1, byte_pos - 1 do
    if content:sub(i, i) == "\n" then
      count = count + 1
    end
  end
  return count
end

--- Locate a unique exact match of `before` in `bufnr` without mutating the
--- buffer yet (so review_edits can inspect old_lines vs new_lines first).
--- Returns plan, err where plan has:
---   start_line (1-indexed), end_line (1-indexed inclusive),
---   old_slice (string[]), new_slice (string[]),
---   total_before (int), line_delta (int)
function M.plan_replace(bufnr, before, after)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local content = table.concat(lines, "\n")

  local start_pos, end_pos = content:find(before, 1, true)
  if not start_pos then
    local preview_lines = {}
    for i = 1, math.min(#lines, 20) do
      table.insert(preview_lines, string.format("%4d: %s", i, lines[i]))
    end
    return nil,
      "No match found for target string. "
        .. "The buffer may have changed since you last read it, or whitespace differs.\n"
        .. "First 20 lines of buffer:\n"
        .. table.concat(preview_lines, "\n")
  end

  local second_start = content:find(before, end_pos + 1, true)
  if second_start then
    return nil,
      string.format(
        "Multiple matches found (at line %d and line %d). Include more surrounding context to disambiguate.",
        line_of_offset(content, start_pos),
        line_of_offset(content, second_start)
      )
  end

  local start_line = line_of_offset(content, start_pos)
  local end_line = line_of_offset(content, math.max(start_pos, end_pos))
  -- If `before` ended with a `\n`, end_pos is the newline at the end of a line,
  -- which includes the start of the next line in the spliced span.
  if #before > 0 and before:sub(-1) == "\n" then
    end_line = end_line + 1
  end
  end_line = math.min(end_line, math.max(1, #lines))

  -- Compute exact prefix on start_line and suffix on end_line around the match.
  local line_start_byte = 1
  local cur_line = 1
  while cur_line < start_line do
    local nl = content:find("\n", line_start_byte, true)
    if not nl then
      break
    end
    line_start_byte = nl + 1
    cur_line = cur_line + 1
  end

  local line_end_byte = #content
  local scan_byte = line_start_byte
  local scan_line = start_line
  while scan_line <= end_line do
    local nl = content:find("\n", scan_byte, true)
    if not nl then
      line_end_byte = #content
      break
    end
    if scan_line == end_line then
      line_end_byte = nl - 1
      break
    end
    scan_byte = nl + 1
    scan_line = scan_line + 1
  end

  local prefix = content:sub(line_start_byte, start_pos - 1)
  local suffix = content:sub(end_pos + 1, line_end_byte)
  local combined_hunk = prefix .. after .. suffix
  local new_slice = vim.split(combined_hunk, "\n", { plain = true })
  local old_slice = vim.api.nvim_buf_get_lines(bufnr, start_line - 1, end_line, false)

  return {
    start_line = start_line,
    end_line = end_line,
    old_slice = old_slice,
    new_slice = new_slice,
    total_before = #lines,
    line_delta = #new_slice - #old_slice,
  }
end

--- Apply a planned replacement surgically to `[start_line - 1, end_line)`.
function M.apply_plan(bufnr, plan)
  vim.api.nvim_buf_set_lines(bufnr, plan.start_line - 1, plan.end_line, false, plan.new_slice)
  return vim.api.nvim_buf_line_count(bufnr)
end

--- Save `bufnr` to disk, creating parent directories if needed.
function M.save_buffer(bufnr, filepath)
  local path = filepath or vim.api.nvim_buf_get_name(bufnr)
  if path and path ~= "" then
    local dir = vim.fn.fnamemodify(path, ":h")
    if dir ~= "" and vim.fn.isdirectory(dir) ~= 1 then
      vim.fn.mkdir(dir, "p")
    end
  end
  vim.api.nvim_buf_call(bufnr, function()
    vim.cmd("silent write")
  end)
end

local function glob_matches(rel_path, glob)
  if not glob or glob == "" then
    return true
  end
  local regpat = vim.fn.glob2regpat(glob)
  if vim.fn.matchstr(rel_path, regpat) ~= "" then
    return true
  end
  -- Also allow filename-only globs like "*.lua" to match nested paths.
  if not glob:find("/", 1, true) then
    local base = vim.fn.fnamemodify(rel_path, ":t")
    return vim.fn.matchstr(base, regpat) ~= ""
  end
  return false
end

--- Search across workspace files, overlaying live in-memory buffer content for
--- any open buffer that has unsaved changes (`modified`) or does not exist on
--- disk yet so stale disk lines never shadow live Neovim edits.
---
--- opts: { pattern, search_dir, glob, ignore_case }
--- Returns list of { file = rel_path, line = int, text = string, modified = bool }.
function M.search_workspace(opts)
  local workspace = strip_trailing_slash(M.get_workspace())
  local ws_real = strip_trailing_slash(vim.fn.resolve(workspace))
  local search_dir = strip_trailing_slash(opts.search_dir or workspace)
  local search_real = strip_trailing_slash(vim.fn.resolve(search_dir))
  local pattern = opts.pattern
  local glob = opts.glob
  local ignore_case = opts.ignore_case == true

  -- 1. Identify open loaded buffers inside search_dir that differ from disk
  --    (modified == true OR not yet written to disk).
  local overlay_by_real = {}
  local overlay_list = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b) then
      local bt = vim.bo[b].buftype
      local name = vim.api.nvim_buf_get_name(b)
      if (bt == "" or bt == "acwrite") and name ~= "" then
        local b_abs, b_real = M.normalize_paths(name, workspace)
        if is_within(b_real, search_real) or is_within(b_abs, search_dir) then
          local on_disk = uv.fs_stat(b_real) ~= nil
          if vim.bo[b].modified or not on_disk then
            local rel = M.rel_path(b_real)
            if glob_matches(rel, glob) then
              overlay_by_real[b_real] = b
              overlay_by_real[b_abs] = b
              table.insert(overlay_list, { bufnr = b, rel = rel })
            else
              -- Even if filtered out by glob, still suppress any rg match on it.
              overlay_by_real[b_real] = b
              overlay_by_real[b_abs] = b
            end
          end
        end
      end
    end
  end

  local results = {}

  -- 2. Run disk search (`rg` when available, otherwise `vimgrep`), skipping
  --    any file shadowed by an unsaved/modified open buffer.
  if vim.fn.executable("rg") == 1 then
    local cmd = { "rg", "--no-heading", "--line-number", "--color=never", "--fixed-strings" }
    if ignore_case then
      table.insert(cmd, "--ignore-case")
    end
    if glob and glob ~= "" then
      table.insert(cmd, "--glob")
      table.insert(cmd, glob)
    end
    table.insert(cmd, "--")
    table.insert(cmd, pattern)
    table.insert(cmd, search_dir)

    local rg_result = vim.system(cmd, { text = true, timeout = 15000 }):wait()
    if rg_result.stdout and rg_result.stdout ~= "" then
      for line in rg_result.stdout:gmatch("[^\n]+") do
        local file, lnum, text = line:match("^(.+):(%d+):(.*)$")
        if file then
          local f_abs, f_real = M.normalize_paths(file, workspace)
          if not overlay_by_real[f_real] and not overlay_by_real[f_abs] then
            local rel = file
            if is_within(f_abs, workspace) then
              rel = f_abs:sub(#workspace + 2)
            elseif is_within(f_real, ws_real) then
              rel = f_real:sub(#ws_real + 2)
            end
            table.insert(results, {
              file = rel,
              line = tonumber(lnum),
              text = text,
            })
          end
        end
      end
    end
  else
    -- Fallback directory walk in pure Lua when rg is unavailable (avoids
    -- clobbering the user's quickfix list via :vimgrep).
    local needle = ignore_case and pattern:lower() or pattern
    local function walk(dir)
      local handle = uv.fs_scandir(dir)
      if not handle then
        return
      end
      while true do
        local name, ftype = uv.fs_scandir_next(handle)
        if not name then
          break
        end
        if name:sub(1, 1) ~= "." then
          local full = dir .. "/" .. name
          if ftype == "directory" then
            walk(full)
          elseif ftype == "file" then
            local f_abs, f_real = M.normalize_paths(full, workspace)
            local rel = M.rel_path(f_real)
            if not overlay_by_real[f_real] and not overlay_by_real[f_abs] and glob_matches(rel, glob) then
              local fd = uv.fs_open(full, "r", 438)
              if fd then
                local st = uv.fs_fstat(fd)
                if st and st.size < 2 * 1024 * 1024 then
                  local data = uv.fs_read(fd, st.size, 0)
                  if data and not data:find("%z") then
                    local lnum = 0
                    for l in (data .. "\n"):gmatch("(.-)\n") do
                      lnum = lnum + 1
                      local hay = ignore_case and l:lower() or l
                      if hay:find(needle, 1, true) then
                        table.insert(results, { file = rel, line = lnum, text = l })
                      end
                    end
                  end
                end
                uv.fs_close(fd)
              end
            end
          end
        end
      end
    end
    walk(search_dir)
  end

  -- 3. Search live in-memory lines of modified / unsaved buffers.
  local needle = ignore_case and pattern:lower() or pattern
  for _, item in ipairs(overlay_list) do
    local lines = vim.api.nvim_buf_get_lines(item.bufnr, 0, -1, false)
    for i, l in ipairs(lines) do
      local hay = ignore_case and l:lower() or l
      if hay:find(needle, 1, true) then
        table.insert(results, {
          file = item.rel,
          line = i,
          text = l,
          modified = true,
        })
      end
    end
  end

  table.sort(results, function(a, b)
    if a.file ~= b.file then
      return a.file < b.file
    end
    return (a.line or 0) < (b.line or 0)
  end)

  return results
end

return M
