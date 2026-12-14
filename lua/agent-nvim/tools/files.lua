local registry = require("agent-nvim.mcp.registry")
local buffer_io = require("agent-nvim.buffer_io")
local util = require("agent-nvim.util")
local format = require("agent-nvim.tools.format")

registry.register("read_file", {
  annotations = {
    title = "Read File",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Read a file from its open Neovim buffer (including unsaved edits) or load it into a buffer from disk. "
    .. "Condensed by default (first `read_limit` lines); pass `start_line`/`end_line`, `limit`, or `verbose=true` to read larger ranges.",
  inputSchema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "File path (relative to workspace, or absolute within workspace)",
      },
      start_line = {
        type = "integer",
        description = "Start line (1-indexed, inclusive). Default: 1.",
      },
      end_line = {
        type = "integer",
        description = "End line (1-indexed, inclusive). Overrides default read_limit when specified.",
      },
      limit = {
        type = "integer",
        description = "Max lines to read starting at start_line. Default: config.tools.read_limit (100).",
      },
      verbose = {
        type = "boolean",
        description = "When true, return the entire remaining file without line-count or line-length caps.",
      },
    },
    required = { "path" },
  },
}, function(args)
  local filepath, err = buffer_io.resolve_path(args.path)
  if not filepath then
    error(err)
  end

  local bufnr, buf_err = buffer_io.ensure_buffer(filepath, { display_path = args.path })
  if not bufnr then
    error(buf_err)
  end

  return format.format_buffer_read(bufnr, buffer_io.rel_path(filepath), args)
end)

registry.register("edit_file", {
  annotations = {
    title = "Edit File",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = false,
    openWorldHint = false,
  },
  async = true,
  description = "Edit a file via its Neovim buffer by finding an exact string match and replacing it. "
    .. "May pause for user diff approval when `config.review_edits = true` (default); if rejected, ask the user or propose a revised edit. "
    .. "Saves to disk automatically when backed by a file (or updates in-memory for unsaved buffers unless save=true). "
    .. "The 'old_string' must appear exactly once. Always read_file first to see current buffer content.",
  inputSchema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "File path (relative to workspace, or absolute within workspace)",
      },
      old_string = {
        type = "string",
        description = "The exact text to find. Must match exactly once in the buffer.",
      },
      new_string = {
        type = "string",
        description = "The replacement text. Use empty string to delete the matched text.",
      },
      save = {
        type = "boolean",
        description = "Save buffer to disk after edit. Default: true if file exists on disk, false for unsaved buffers.",
      },
    },
    required = { "path", "old_string", "new_string" },
  },
}, function(args, resolve, progress_fn, ctx)
  local config = require("agent-nvim").config
  local filepath, err = buffer_io.resolve_path(args.path)
  if not filepath then
    error(err)
  end

  local bufnr, buf_err, meta = buffer_io.ensure_buffer(filepath, { display_path = args.path })
  if not bufnr then
    error(buf_err)
  end

  local plan, plan_err = buffer_io.plan_replace(bufnr, args.old_string, args.new_string)
  if not plan then
    error(plan_err)
  end

  local rel_path = buffer_io.rel_path(filepath)
  local should_save = args.save
  if should_save == nil then
    should_save = meta.on_disk
  end

  local function apply_edit()
    local total_after = buffer_io.apply_plan(bufnr, plan)
    if should_save then
      buffer_io.save_buffer(bufnr, filepath)
    end
    local result_msg = string.format("Edited %s at line %d", rel_path, plan.start_line)
    if plan.line_delta ~= 0 then
      result_msg = result_msg .. string.format(" (%+d lines)", plan.line_delta)
    end
    if should_save then
      result_msg = result_msg .. string.format(". File saved (%d lines total).", total_after)
    else
      result_msg = result_msg .. string.format(". Buffer updated (%d lines total, unsaved).", total_after)
    end
    return result_msg
  end

  if config.review_edits == false then
    resolve(apply_edit())
    return
  end

  local review = require("agent-nvim.review")

  local client_decision, client_reason = review.decision_from_responses(ctx and ctx.input_responses, "review")
  if client_decision then
    review.clear_preview(bufnr)
    if client_decision == "accept" then
      resolve(apply_edit())
    else
      local msg = string.format("Edit to %s at line %d rejected by user.", rel_path, plan.start_line)
      if client_reason then
        msg = msg .. " Reason: " .. client_reason .. "."
      end
      msg = msg .. " Ask the user how to proceed or propose a revised edit."
      resolve(msg, true)
    end
    return
  end

  if review.review_via_client(ctx) then
    util.show_buffer_in_code_window(bufnr, plan.start_line, 0, { focus = false })
    review.show_preview(bufnr, plan.start_line, plan.old_slice, plan.new_slice)
    vim.notify("MCP: edit awaiting client approval — " .. rel_path, vim.log.levels.INFO)
    require("agent-nvim.mcp.mrtr").request(ctx, {
      review = review.approval_request(
        string.format("agent-nvim wants to edit %s at line %d. Apply the change?", rel_path, plan.start_line)
      ),
    })
    return
  end

  util.show_buffer_in_code_window(bufnr, plan.start_line, 0, { focus = true })
  vim.cmd("normal! zz")

  review.show_diff(bufnr, plan.start_line, plan.old_slice, plan.new_slice, function(decision, reason)
    if decision == "accept" then
      resolve(apply_edit())
    elseif decision == "reject" then
      local msg = string.format("Edit to %s at line %d rejected by user.", rel_path, plan.start_line)
      if reason then
        msg = msg .. " Reason: " .. reason .. "."
      end
      msg = msg .. " Ask the user how to proceed or propose a revised edit."
      resolve(msg, true)
    elseif decision == "edit" then
      apply_edit()
      vim.api.nvim_win_set_cursor(0, { plan.start_line, 0 })
      vim.notify("MCP: Edit applied — make your changes, :w to finalize", vim.log.levels.INFO)
      local end_line = plan.start_line + #plan.new_slice - 1
      vim.api.nvim_create_autocmd("BufWritePost", {
        buffer = bufnr,
        once = true,
        callback = function()
          local final_lines = vim.api.nvim_buf_get_lines(bufnr, plan.start_line - 1, end_line, false)
          local final_content = table.concat(final_lines, "\n")
          local proposed_content = table.concat(plan.new_slice, "\n")
          if final_content == proposed_content then
            resolve(string.format("Edited %s at line %d. User accepted as proposed.", rel_path, plan.start_line))
          else
            resolve(
              string.format(
                "Edited %s at line %d. User modified the edit. Final content at lines %d-%d:\n%s",
                rel_path,
                plan.start_line,
                plan.start_line,
                end_line,
                final_content
              )
            )
          end
        end,
      })
    end
  end, progress_fn)
end)

registry.register("write_file", {
  annotations = {
    title = "Write File",
    readOnlyHint = false,
    destructiveHint = true,
    idempotentHint = true,
    openWorldHint = false,
  },
  async = true,
  description = "Create or overwrite a file (and its Neovim buffer) with the given content. "
    .. "Overwriting an existing file may pause for user diff approval when `config.review_edits = true` (brand-new files write directly unless `config.review_new_files = true`). "
    .. "Use this for new files or complete rewrites. For partial edits, use edit_file instead.",
  inputSchema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "File path (relative to workspace, or absolute within workspace). Parent directories are created if needed.",
      },
      content = {
        type = "string",
        description = "Full file content",
      },
    },
    required = { "path", "content" },
  },
}, function(args, resolve, progress_fn, ctx)
  local config = require("agent-nvim").config
  local filepath, err = buffer_io.resolve_path(args.path)
  if not filepath then
    error(err)
  end

  local existing_buf = buffer_io.find_open_buffer(filepath)
  local is_new = (vim.fn.filereadable(filepath) ~= 1) and (existing_buf == nil)

  local bufnr, buf_err = buffer_io.ensure_buffer(filepath, { create = true, display_path = args.path })
  if not bufnr then
    error(buf_err)
  end

  local new_lines = buffer_io.string_to_lines(args.content)
  local rel_path = buffer_io.rel_path(filepath)

  local function apply_write()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, new_lines)
    buffer_io.save_buffer(bufnr, filepath)
    return string.format("Written %s (%d lines)", rel_path, #new_lines)
  end

  if config.review_edits == false or (is_new and not config.review_new_files) then
    resolve(apply_write())
    return
  end

  local old_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local review = require("agent-nvim.review")

  local client_decision, client_reason = review.decision_from_responses(ctx and ctx.input_responses, "review")
  if client_decision then
    review.clear_preview(bufnr)
    if client_decision == "accept" then
      resolve(apply_write())
    else
      local msg = string.format("Write to %s rejected by user.", rel_path)
      if client_reason then
        msg = msg .. " Reason: " .. client_reason .. "."
      end
      msg = msg .. " Ask the user how to proceed or propose a revised change."
      resolve(msg, true)
    end
    return
  end

  if review.review_via_client(ctx) then
    util.show_buffer_in_code_window(bufnr, 1, 0, { focus = false })
    review.show_preview(bufnr, 1, old_lines, new_lines)
    vim.notify("MCP: write awaiting client approval — " .. rel_path, vim.log.levels.INFO)
    require("agent-nvim.mcp.mrtr").request(ctx, {
      review = review.approval_request(
        string.format("agent-nvim wants to overwrite %s (%d lines). Apply the change?", rel_path, #new_lines)
      ),
    })
    return
  end

  util.show_buffer_in_code_window(bufnr, 1, 0, { focus = true })

  review.show_diff(bufnr, 1, old_lines, new_lines, function(decision, reason)
    if decision == "accept" then
      resolve(apply_write())
    elseif decision == "reject" then
      local msg = string.format("Write to %s rejected by user.", rel_path)
      if reason then
        msg = msg .. " Reason: " .. reason .. "."
      end
      msg = msg .. " Ask the user how to proceed or propose a revised change."
      resolve(msg, true)
    elseif decision == "edit" then
      apply_write()
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      vim.notify("MCP: Write applied — make your changes, :w to finalize", vim.log.levels.INFO)
      vim.api.nvim_create_autocmd("BufWritePost", {
        buffer = bufnr,
        once = true,
        callback = function()
          local final_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
          local final_content = table.concat(final_lines, "\n")
          local proposed_content = table.concat(new_lines, "\n")
          if final_content == proposed_content then
            resolve(string.format("Written %s (%d lines). User accepted as proposed.", rel_path, #new_lines))
          else
            resolve(
              string.format("Written %s. User modified the content. Final file (%d lines).", rel_path, #final_lines)
            )
          end
        end,
      })
    end
  end, progress_fn)
end)

registry.register("run", {
  annotations = {
    title = "Run Shell Command",
    readOnlyHint = false,
    destructiveHint = true,
    idempotentHint = false,
    openWorldHint = true,
  },
  description = "Execute a shell command in the workspace root and return exit code + condensed output. "
    .. "Long output is head/tail truncated by default; pass max_lines or verbose=true for full output.",
  inputSchema = {
    type = "object",
    properties = {
      command = {
        type = "string",
        description = "Shell command to execute",
      },
      timeout = {
        type = "integer",
        description = "Timeout in milliseconds. Default: 30000 (30 seconds).",
      },
      max_lines = {
        type = "integer",
        description = "Maximum output lines to return. Default: config.tools.exec_max_lines (80).",
      },
      verbose = {
        type = "boolean",
        description = "Return full untruncated stdout/stderr. Default: false.",
      },
    },
    required = { "command" },
  },
}, function(args)
  local config = require("agent-nvim").config
  if config.allow_code_execution == false then
    error("Code execution is disabled (allow_code_execution = false)")
  end

  local cwd = buffer_io.get_workspace()
  local timeout = args.timeout or 30000

  local stdout_chunks = {}
  local stderr_chunks = {}
  local timed_out = false
  local obj = vim.system({ "sh", "-c", args.command }, {
    text = true,
    cwd = cwd,
    timeout = timeout,
    stdout = function(_, data)
      if data then
        table.insert(stdout_chunks, data)
      end
    end,
    stderr = function(_, data)
      if data then
        table.insert(stderr_chunks, data)
      end
    end,
  })
  local result = obj:wait(timeout)
  if not result then
    timed_out = true
    pcall(obj.kill, obj, "sigkill")
  elseif result.code == 124 then
    timed_out = true
  end

  local stdout_str = (result and result.stdout) or table.concat(stdout_chunks)
  local stderr_str = (result and result.stderr) or table.concat(stderr_chunks)

  local output = {}
  if stdout_str and stdout_str ~= "" then
    table.insert(output, (stdout_str:gsub("\n$", "")))
  end
  if stderr_str and stderr_str ~= "" then
    table.insert(output, "stderr:\n" .. (stderr_str:gsub("\n$", "")))
  end

  local raw_text = table.concat(output, "\n")
  local body = format.truncate_output(raw_text, {
    max_lines = args.max_lines,
    verbose = args.verbose == true,
    empty = "(no output)",
  })

  if timed_out then
    return string.format("timed out after %dms\n%s", timeout, body)
  end

  return string.format("exit %d\n%s", result.code or -1, body)
end)

registry.register("list_files", {
  annotations = {
    title = "List Files",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "List files and directories in the workspace (condensed plain-text paths, directories suffixed with '/'). "
    .. "Capped by default; pass limit or verbose=true (includes file sizes) for more.",
  inputSchema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "Directory path relative to workspace. Default: workspace root.",
      },
      glob = {
        type = "string",
        description = "Filter by glob pattern (e.g. '*.lua', '*.rs'). Default: show all.",
      },
      recursive = {
        type = "boolean",
        description = "List recursively. Default: false.",
      },
      max_depth = {
        type = "integer",
        description = "Max recursion depth. Default: 5.",
      },
      limit = {
        type = "integer",
        description = "Maximum entries to display. Default: config.tools.list_limit (100).",
      },
      verbose = {
        type = "boolean",
        description = "Include file byte sizes and disable default entry cap. Default: false.",
      },
    },
  },
}, function(args)
  local dir_path
  if args.path then
    local resolved, err = buffer_io.resolve_path(args.path)
    if not resolved then
      error(err)
    end
    dir_path = resolved
  else
    dir_path = buffer_io.get_workspace()
  end

  if vim.fn.isdirectory(dir_path) ~= 1 then
    error("Not a directory: " .. (args.path or "."))
  end

  local glob = args.glob
  local recursive = args.recursive == true
  local max_depth = args.max_depth or 5
  local verbose = args.verbose == true
  local uv = vim.uv or vim.loop

  local results = {}

  local function scan(dir, depth)
    if depth > max_depth then
      return
    end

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
        local full_path = dir .. "/" .. name
        local matches = true

        if glob then
          matches = vim.fn.matchstr(name, vim.fn.glob2regpat(glob)) ~= ""
        end

        if matches then
          local entry = {
            name = buffer_io.rel_path(full_path),
            type = ftype or "file",
          }
          if verbose and ftype == "file" then
            local stat = uv.fs_stat(full_path)
            if stat then
              entry.size = stat.size
            end
          end
          table.insert(results, entry)
        end

        if ftype == "directory" and recursive then
          scan(full_path, depth + 1)
        end
      end
    end
  end

  scan(dir_path, 1)

  table.sort(results, function(a, b)
    if a.type ~= b.type then
      return a.type == "directory"
    end
    return a.name < b.name
  end)

  local lines = {}
  for _, e in ipairs(results) do
    if e.type == "directory" then
      table.insert(lines, e.name .. "/")
    elseif verbose and e.size then
      table.insert(lines, string.format("%s (%dB)", e.name, e.size))
    else
      table.insert(lines, e.name)
    end
  end

  return format.join_capped(lines, {
    limit = args.limit,
    default_limit = format.cfg().list_limit,
    verbose = verbose,
    empty = "(empty directory)",
    hint = "narrow path/glob or pass limit/verbose=true",
  })
end)

registry.register("search_files", {
  annotations = {
    title = "Search Files",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Search for text across workspace files, prioritizing live unsaved changes in open Neovim buffers over disk. "
    .. "Returns condensed `path:line: text` lines capped at `search_limit` by default.",
  inputSchema = {
    type = "object",
    properties = {
      pattern = {
        type = "string",
        description = "Text to search for (literal match)",
      },
      glob = {
        type = "string",
        description = "File glob to restrict search (e.g. '**/*.lua'). Default: '**/*'.",
      },
      path = {
        type = "string",
        description = "Subdirectory to search within (relative to workspace). Default: entire workspace.",
      },
      ignore_case = {
        type = "boolean",
        description = "Case-insensitive search. Default: false.",
      },
      limit = {
        type = "integer",
        description = "Maximum matches to return. Default: config.tools.search_limit (50).",
      },
      verbose = {
        type = "boolean",
        description = "Return all matches without line-length clipping. Default: false.",
      },
    },
    required = { "pattern" },
  },
}, function(args)
  local search_dir = buffer_io.get_workspace()
  if args.path then
    local resolved, err = buffer_io.resolve_path(args.path)
    if not resolved then
      error(err)
    end
    search_dir = resolved
  end

  local results = buffer_io.search_workspace({
    pattern = args.pattern,
    glob = args.glob,
    search_dir = search_dir,
    ignore_case = args.ignore_case == true,
  })

  local verbose = args.verbose == true
  local files_seen = {}
  local file_count = 0
  local lines = {}
  for _, r in ipairs(results) do
    if not files_seen[r.file] then
      files_seen[r.file] = true
      file_count = file_count + 1
    end
    local mod_mark = r.modified and "*" or ""
    local body = verbose and r.text or format.clip_line(vim.trim(r.text), nil, false)
    table.insert(lines, string.format("%s:%d%s: %s", r.file, r.line, mod_mark, body))
  end

  return format.join_capped(lines, {
    limit = args.limit,
    default_limit = format.cfg().search_limit,
    verbose = verbose,
    empty = "No matches",
    hint = string.format("across %d files; narrow pattern/path or raise limit", file_count),
  })
end)

registry.register("diagnostics", {
  annotations = {
    title = "Get Diagnostics",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get LSP diagnostics (errors, warnings, hints) for open buffers or a specific file (loads the file into a buffer if not yet open). Condensed 1-line format by default.",
  inputSchema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "File path to get diagnostics for. Default: all open buffers.",
      },
      severity = {
        type = "string",
        enum = { "error", "warn", "info", "hint" },
        description = "Filter by minimum severity. Default: all.",
      },
      limit = {
        type = "integer",
        description = "Max diagnostics to display. Default: config.tools.search_limit (50).",
      },
      verbose = {
        type = "boolean",
        description = "Show full multi-line diagnostic messages and disable item cap. Default: false.",
      },
    },
  },
}, function(args)
  local bufnr = nil

  if args.path then
    local filepath, err = buffer_io.resolve_path(args.path)
    if not filepath then
      error(err)
    end
    local ensured, buf_err = buffer_io.ensure_buffer(filepath, { display_path = args.path })
    if not ensured then
      error(buf_err)
    end
    bufnr = ensured
  end

  local opts = {}
  if args.severity then
    local severity_map = {
      error = vim.diagnostic.severity.ERROR,
      warn = vim.diagnostic.severity.WARN,
      info = vim.diagnostic.severity.INFO,
      hint = vim.diagnostic.severity.HINT,
    }
    opts.severity = severity_map[args.severity]
  end

  local notes = {}
  local modified_files = {}
  if bufnr then
    if vim.bo[bufnr].modified then
      local name = vim.api.nvim_buf_get_name(bufnr)
      table.insert(modified_files, name ~= "" and buffer_io.rel_path(name) or ("#" .. bufnr))
    end
    if #vim.lsp.get_clients({ bufnr = bufnr }) == 0 then
      table.insert(notes, "no LSP client attached to target buffer")
    end
  else
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(b) and vim.bo[b].buflisted and vim.bo[b].modified and util.is_code_buf(b) then
        local name = vim.api.nvim_buf_get_name(b)
        table.insert(modified_files, name ~= "" and buffer_io.rel_path(name) or ("#" .. b))
      end
    end
  end
  if #modified_files > 0 then
    local shown = vim.list_slice(modified_files, 1, math.min(3, #modified_files))
    local extra = #modified_files > 3 and string.format(" +%d more", #modified_files - 3) or ""
    table.insert(
      notes,
      string.format(
        "unsaved edits in %s%s; save-triggered linters (e.g. rust-analyzer flycheck) update after :write",
        table.concat(shown, ", "),
        extra
      )
    )
  end
  local note_suffix = #notes > 0 and (" (note: " .. table.concat(notes, "; ") .. ")") or ""

  local diagnostics = vim.diagnostic.get(bufnr, opts)
  if #diagnostics == 0 then
    return "No diagnostics" .. note_suffix
  end

  local sev_short = { "E", "W", "I", "H" }
  local counts = { 0, 0, 0, 0 }
  local verbose = args.verbose == true
  local lines = {}

  for _, d in ipairs(diagnostics) do
    if d.severity and counts[d.severity] ~= nil then
      counts[d.severity] = counts[d.severity] + 1
    end
    local file = ""
    if d.bufnr and vim.api.nvim_buf_is_valid(d.bufnr) then
      file = buffer_io.rel_path(vim.api.nvim_buf_get_name(d.bufnr))
    end
    local tag = sev_short[d.severity] or "?"
    local src = (d.source and d.source ~= "") and (" [" .. d.source .. "]") or ""
    local msg = d.message or ""
    if not verbose then
      msg = format.clip_line((msg:gsub("%s+", " ")), nil, false)
    end
    table.insert(lines, string.format("%s %s:%d:%d%s %s", tag, file, d.lnum + 1, d.col + 1, src, msg))
  end

  local summary = string.format("%dE %dW %dI %dH (%d total)", counts[1], counts[2], counts[3], counts[4], #diagnostics)
    .. note_suffix
  return format.join_capped(lines, {
    header = summary,
    limit = args.limit,
    default_limit = format.cfg().search_limit,
    verbose = verbose,
    hint = "filter by path/severity or pass limit/verbose=true",
  })
end)
