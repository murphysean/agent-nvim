local registry = require("agent-nvim.mcp.registry")
local buffer_io = require("agent-nvim.buffer_io")
local util = require("agent-nvim.util")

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

  if args.file then
    local filepath, err = buffer_io.resolve_path(args.file, { allow_outside = opts.allow_outside })
    if not filepath then
      error(err)
    end
    local bufnr, buf_err = buffer_io.ensure_buffer(filepath, {
      create = opts.create,
      display_path = args.file,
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
  description = "List all open buffers with their file paths, modified status, and buffer numbers",
  inputSchema = {
    type = "object",
    properties = {
      listed_only = {
        type = "boolean",
        description = "Only show listed (visible) buffers. Default true.",
      },
    },
  },
}, function(args)
  local listed_only = args.listed_only ~= false
  local buffers = vim.api.nvim_list_bufs()
  local result = {}

  for _, buf in ipairs(buffers) do
    if vim.api.nvim_buf_is_valid(buf) then
      local listed = vim.api.nvim_get_option_value("buflisted", { buf = buf })
      if not listed_only or listed then
        local name = vim.api.nvim_buf_get_name(buf)
        local modified = vim.api.nvim_get_option_value("modified", { buf = buf })
        local loaded = vim.api.nvim_buf_is_loaded(buf)
        local line_count = loaded and vim.api.nvim_buf_line_count(buf) or 0

        table.insert(result, {
          bufnr = buf,
          name = name ~= "" and buffer_io.rel_path(name) or "[No Name]",
          modified = modified,
          loaded = loaded,
          line_count = line_count,
        })
      end
    end
  end

  return vim.json.encode(result)
end)

registry.register("buffer_get_content", {
  annotations = {
    title = "Get Buffer Content",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get the content of a buffer with line numbers. Defaults to the active code buffer. "
    .. "Opens the file into a buffer if `file` is passed and not yet open.",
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
      start_line = {
        type = "integer",
        description = "Start line (1-indexed, inclusive). Default: 1 (beginning of file).",
      },
      end_line = {
        type = "integer",
        description = "End line (1-indexed, inclusive). Default: end of file.",
      },
    },
  },
}, function(args)
  local bufnr = resolve_target_buffer(args)
  local total_lines = vim.api.nvim_buf_line_count(bufnr)
  local start_idx = math.max(0, (args.start_line or 1) - 1)
  local end_idx = args.end_line or total_lines
  local lines = vim.api.nvim_buf_get_lines(bufnr, start_idx, end_idx, false)

  local numbered = {}
  for i, line in ipairs(lines) do
    local line_num = start_idx + i
    table.insert(numbered, string.format("%4d\t%s", line_num, line))
  end

  local name = vim.api.nvim_buf_get_name(bufnr)
  local header = string.format("File: %s (%d lines total)", buffer_io.rel_path(name), total_lines)
  return header .. "\n" .. table.concat(numbered, "\n")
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
  vim.api.nvim_win_call(win, function()
    vim.api.nvim_cmd({ cmd = "edit", args = { args.file } }, {})
    bufnr = vim.api.nvim_get_current_buf()
    if args.line then
      local total = math.max(1, vim.api.nvim_buf_line_count(bufnr))
      local lnum = math.max(1, math.min(args.line, total))
      local col = math.max(0, (args.column or 1) - 1)
      pcall(vim.api.nvim_win_set_cursor, win, { lnum, col })
    end
  end)

  return vim.json.encode({
    bufnr = bufnr,
    file = vim.api.nvim_buf_get_name(bufnr),
    line_count = vim.api.nvim_buf_line_count(bufnr),
  })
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
  return "Buffer " .. bufnr .. " closed"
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
  local result_msg = string.format("Edit applied at line %d", plan.start_line)
  if plan.line_delta ~= 0 then
    result_msg = result_msg .. string.format(" (%+d lines)", plan.line_delta)
  end
  result_msg = result_msg .. string.format(". Buffer now has %d lines.", new_line_count)

  return result_msg
end)
