local registry = require("agent-nvim.mcp.registry")
local buffer_io = require("agent-nvim.buffer_io")
local util = require("agent-nvim.util")

registry.register("cursor_get", {
  annotations = {
    title = "Get Cursor Position",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get the current cursor position (line, column) in the active code buffer",
  inputSchema = {
    type = "object",
    properties = vim.empty_dict(),
  },
}, function(_)
  local buf, line, col = util.code_cursor()
  return vim.json.encode({
    file = buffer_io.rel_path(vim.api.nvim_buf_get_name(buf)),
    bufnr = buf,
    line = line,
    column = col + 1,
  })
end)

registry.register("cursor_set", {
  annotations = {
    title = "Set Cursor Position",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Move the cursor to a specific position in the active code buffer (or specified file/buffer)",
  inputSchema = {
    type = "object",
    properties = {
      line = {
        type = "integer",
        description = "Line number (1-indexed)",
      },
      column = {
        type = "integer",
        description = "Column number (1-indexed). Default 1.",
      },
      file = {
        type = "string",
        description = "Optional file path to show and move cursor in.",
      },
      buffer = {
        type = "integer",
        description = "Optional buffer number.",
      },
    },
    required = { "line" },
  },
}, function(args)
  local bufnr = args.buffer
  if not bufnr and args.file then
    local filepath, err = buffer_io.resolve_path(args.file)
    if not filepath then
      error(err)
    end
    local ensured, buf_err = buffer_io.ensure_buffer(filepath, { display_path = args.file })
    if not ensured then
      error(buf_err)
    end
    bufnr = ensured
  end
  bufnr = bufnr or util.code_buf()
  local col = math.max(0, (args.column or 1) - 1)
  util.show_buffer_in_code_window(bufnr, args.line, col, { focus = false })
  return "Cursor moved to line " .. args.line .. ", column " .. (args.column or 1)
end)

registry.register("search", {
  annotations = {
    title = "Search Buffer",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Search for text in the active code buffer (or specified buffer/file) and return matching lines. "
    .. "Defaults to literal (exact) string matching. Set regex=true for vim regex patterns.",
  inputSchema = {
    type = "object",
    properties = {
      pattern = {
        type = "string",
        description = "Text to search for (literal match by default)",
      },
      regex = {
        type = "boolean",
        description = "Treat pattern as a vim regex. Default: false (literal match).",
      },
      ignore_case = {
        type = "boolean",
        description = "Case-insensitive matching. Default: true.",
      },
      buffer = {
        type = "integer",
        description = "Buffer number to search. Default: active code buffer.",
      },
      file = {
        type = "string",
        description = "File path to search (loads into buffer if not open).",
      },
    },
    required = { "pattern" },
  },
}, function(args)
  local bufnr = args.buffer
  if not bufnr and args.file then
    local filepath, err = buffer_io.resolve_path(args.file)
    if not filepath then
      error(err)
    end
    local ensured, buf_err = buffer_io.ensure_buffer(filepath, { display_path = args.file })
    if not ensured then
      error(buf_err)
    end
    bufnr = ensured
  end
  bufnr = bufnr or util.code_buf()

  local pattern = args.pattern
  local use_regex = args.regex == true
  local ignore_case = args.ignore_case ~= false

  if not use_regex then
    pattern = vim.fn.escape(pattern, "\\/.*$^~[]")
  end

  if ignore_case then
    pattern = "\\c" .. pattern
  end

  local matches = {}
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for i, line in ipairs(lines) do
    if vim.fn.match(line, pattern) >= 0 then
      table.insert(matches, {
        line = i,
        text = line,
      })
    end
  end

  return vim.json.encode(matches)
end)

registry.register("mark_set", {
  annotations = {
    title = "Set Mark",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Set a named mark at a position in the active code buffer. Uppercase marks (A-Z) are global across files, lowercase (a-z) are buffer-local.",
  inputSchema = {
    type = "object",
    properties = {
      mark = {
        type = "string",
        description = "Mark name (a-z for local, A-Z for global)",
      },
      line = {
        type = "integer",
        description = "Line number (1-indexed). Default: code buffer cursor line.",
      },
      column = {
        type = "integer",
        description = "Column (0-indexed). Default: 0.",
      },
      buffer = {
        type = "integer",
        description = "Target buffer number. Default: active code buffer.",
      },
    },
    required = { "mark" },
  },
}, function(args)
  local bufnr, cur_line = util.code_cursor(args.buffer)
  local line = args.line or cur_line
  local col = args.column or 0
  vim.api.nvim_buf_set_mark(bufnr, args.mark, line, col, {})
  return string.format("Mark '%s' set at line %d, col %d", args.mark, line, col)
end)

registry.register("mark_get", {
  annotations = {
    title = "Get Marks",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get all marks and their positions in the active code buffer",
  inputSchema = {
    type = "object",
    properties = {
      buffer = {
        type = "integer",
        description = "Target buffer number. Default: active code buffer.",
      },
    },
  },
}, function(args)
  local bufnr = args.buffer or util.code_buf()
  local marks = {}
  local all_marks = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"

  for i = 1, #all_marks do
    local mark = all_marks:sub(i, i)
    local pos = vim.api.nvim_buf_get_mark(bufnr, mark)
    if pos[1] > 0 then
      table.insert(marks, {
        mark = mark,
        line = pos[1],
        column = pos[2],
      })
    end
  end

  return vim.json.encode(marks)
end)
