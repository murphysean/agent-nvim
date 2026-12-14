local registry = require("agent-nvim.mcp.registry")
local buffer_io = require("agent-nvim.buffer_io")
local util = require("agent-nvim.util")
local format = require("agent-nvim.tools.format")

local function resolve_target_buffer(args, opts)
  opts = opts or {}
  if args.buffer then
    if not vim.api.nvim_buf_is_valid(args.buffer) then
      error("Invalid buffer: " .. tostring(args.buffer))
    end
    if not vim.api.nvim_buf_is_loaded(args.buffer) then
      vim.fn.bufload(args.buffer)
    end
    return args.buffer
  end

  local raw_path = args.path or args.file
  if raw_path then
    local filepath, err = buffer_io.resolve_path(raw_path, { allow_outside = opts.allow_outside })
    if not filepath then
      error(err)
    end
    local bufnr, buf_err = buffer_io.ensure_buffer(filepath, {
      create = opts.create,
      display_path = raw_path,
    })
    if not bufnr then
      error(buf_err)
    end
    return bufnr
  end

  local bufnr = util.code_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    error("Invalid buffer")
  end
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    vim.fn.bufload(bufnr)
  end
  return bufnr
end

registry.register("buffer_list", {
  annotations = {
    title = "List Buffers",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "List open buffers in condensed 1-line format (`#id [+] path (NL)`).",
  inputSchema = {
    type = "object",
    properties = {
      listed_only = {
        type = "boolean",
        description = "Only show listed (visible) buffers. Default true.",
      },
      verbose = {
        type = "boolean",
        description = "Include filetype, buftype, and loaded flags. Default false.",
      },
    },
  },
}, function(args)
  local listed_only = args.listed_only ~= false
  local verbose = args.verbose == true
  local buffers = vim.api.nvim_list_bufs()
  local active_code = util.code_buf()
  local lines = {}

  for _, buf in ipairs(buffers) do
    if vim.api.nvim_buf_is_valid(buf) then
      local listed = vim.bo[buf].buflisted
      if not listed_only or listed then
        local name = vim.api.nvim_buf_get_name(buf)
        local rel = name ~= "" and buffer_io.rel_path(name) or "[No Name]"
        local modified = vim.bo[buf].modified
        local loaded = vim.api.nvim_buf_is_loaded(buf)
        local line_count = loaded and vim.api.nvim_buf_line_count(buf) or 0
        local cur_mark = (buf == active_code) and "*" or ""
        local mod_mark = modified and " [+]" or ""
        local load_str = loaded and string.format("(%dL)", line_count) or "(unloaded)"

        if verbose then
          table.insert(
            lines,
            string.format(
              "#%d%s%s %s %s ft=%s bt=%s listed=%s",
              buf,
              cur_mark,
              mod_mark,
              rel,
              load_str,
              vim.bo[buf].filetype,
              vim.bo[buf].buftype,
              tostring(listed)
            )
          )
        else
          table.insert(lines, string.format("#%d%s%s %s %s", buf, cur_mark, mod_mark, rel, load_str))
        end
      end
    end
  end

  if #lines == 0 then
    return "No open buffers"
  end
  return table.concat(lines, "\n")
end)

registry.register("buffer_get_content", {
  annotations = {
    title = "Get Buffer Content",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get the content of a buffer with line numbers (defaults to active code buffer). "
    .. "Condensed by default (`read_limit` lines); pass `start_line`/`end_line`, `limit`, or `verbose=true` for larger ranges.",
  inputSchema = {
    type = "object",
    properties = {
      buffer = {
        type = "integer",
        description = "Buffer number",
      },
      file = {
        type = "string",
        description = "File path (alternative to buffer number). Opens the file if not already open.",
      },
      path = {
        type = "string",
        description = "Alias for 'file'.",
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
        description = "Return entire remaining buffer without line-count or line-length caps.",
      },
    },
  },
}, function(args)
  local bufnr = resolve_target_buffer(args)
  local name = vim.api.nvim_buf_get_name(bufnr)
  return format.format_buffer_read(bufnr, buffer_io.rel_path(name), args)
end)

registry.register("buffer_open", {
  annotations = {
    title = "Open Buffer",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Open a file in a buffer inside the code window and optionally jump to a specific line",
  inputSchema = {
    type = "object",
    properties = {
      file = {
        type = "string",
        description = "File path to open",
      },
      line = {
        type = "integer",
        description = "Line number to jump to (1-indexed)",
      },
      column = {
        type = "integer",
        description = "Column number to jump to (1-indexed)",
      },
    },
    required = { "file" },
  },
}, function(args)
  local win = util.ensure_code_window(nil, { focus = false })
  local bufnr
  local lnum = 1
  local col = 1
  vim.api.nvim_win_call(win, function()
    vim.api.nvim_cmd({ cmd = "edit", args = { args.file } }, {})
    bufnr = vim.api.nvim_get_current_buf()
    if args.line then
      local total = math.max(1, vim.api.nvim_buf_line_count(bufnr))
      lnum = math.max(1, math.min(args.line, total))
      col = math.max(1, args.column or 1)
      pcall(vim.api.nvim_win_set_cursor, win, { lnum, col - 1 })
    else
      local cur = vim.api.nvim_win_get_cursor(win)
      lnum, col = cur[1], cur[2] + 1
    end
  end)

  local rel = buffer_io.rel_path(vim.api.nvim_buf_get_name(bufnr))
  return string.format("Opened #%d %s:%d:%d (%dL)", bufnr, rel, lnum, col, vim.api.nvim_buf_line_count(bufnr))
end)

registry.register("buffer_close", {
  annotations = {
    title = "Close Buffer",
    readOnlyHint = false,
    destructiveHint = true,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Close a buffer by number or file path",
  inputSchema = {
    type = "object",
    properties = {
      buffer = {
        type = "integer",
        description = "Buffer number to close",
      },
      file = {
        type = "string",
        description = "File path to close (alternative to buffer number)",
      },
      force = {
        type = "boolean",
        description = "Force close even if modified. Default false.",
      },
    },
  },
}, function(args)
  local bufnr = args.buffer
  if not bufnr and args.file then
    local filepath = buffer_io.resolve_path(args.file, { allow_outside = true })
    bufnr = filepath and buffer_io.find_open_buffer(filepath) or nil
  end

  if not bufnr or bufnr == -1 or not vim.api.nvim_buf_is_valid(bufnr) then
    error("Buffer not found")
  end

  local cmd = args.force and "bdelete!" or "bdelete"
  vim.cmd(cmd .. " " .. bufnr)
  return "Closed buffer #" .. bufnr
end)

registry.register("buffer_edit", {
  annotations = {
    title = "Edit Buffer",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = false,
    openWorldHint = false,
  },
  description = "Edit a buffer in memory (without saving to disk) by finding an exact string match and replacing it. "
    .. "Defaults to the active code buffer. Preserves extmarks, folds, and undo granularity.",
  inputSchema = {
    type = "object",
    properties = {
      buffer = {
        type = "integer",
        description = "Buffer number. Default: active code buffer.",
      },
      file = {
        type = "string",
        description = "File path (alternative to buffer number). Opens the file if not already open.",
      },
      path = {
        type = "string",
        description = "Alias for 'file'.",
      },
      before = {
        type = "string",
        description = "The exact text to find in the buffer. Must match exactly once.",
      },
      after = {
        type = "string",
        description = "The replacement text. Use empty string to delete the matched text.",
      },
    },
    required = { "before", "after" },
  },
}, function(args)
  local bufnr = resolve_target_buffer(args)
  local plan, plan_err = buffer_io.plan_replace(bufnr, args.before, args.after)
  if not plan then
    error(plan_err)
  end

  local new_line_count = buffer_io.apply_plan(bufnr, plan)
  local rel = buffer_io.rel_path(vim.api.nvim_buf_get_name(bufnr))
  local delta = plan.line_delta ~= 0 and string.format(" (%+dL)", plan.line_delta) or ""
  return string.format(
    "Edited buffer #%d (%s) at L%d%s (%dL total, unsaved)",
    bufnr,
    rel,
    plan.start_line,
    delta,
    new_line_count
  )
end)
