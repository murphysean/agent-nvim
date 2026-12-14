local registry = require("agent-nvim.mcp.registry")
local buffer_io = require("agent-nvim.buffer_io")
local util = require("agent-nvim.util")
local format = require("agent-nvim.tools.format")

registry.register("cursor_get", {
  annotations = {
    title = "Get Cursor Position",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get the current cursor position (file:line:column) in the active code buffer (or specified path/buffer)",
  inputSchema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "Optional file path to query cursor position for.",
      },
      buffer = {
        type = "integer",
        description = "Optional buffer number to query cursor position for.",
      },
    },
  },
}, function(args)
  local target_buf = args and args.buffer or nil
  if not target_buf and args and args.path then
    local filepath, err = buffer_io.resolve_path(args.path)
    if not filepath then
      error(err)
    end
    local ensured, buf_err = buffer_io.ensure_buffer(filepath, { display_path = args.path })
    if not ensured then
      error(buf_err)
    end
    target_buf = ensured
  end
  local buf, line, col = util.code_cursor(target_buf)
  local rel = buffer_io.rel_path(vim.api.nvim_buf_get_name(buf))
  return string.format("%s:%d:%d (buf #%d)", rel, line, col + 1, buf)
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
      path = {
        type = "string",
        description = "Alias for 'file'.",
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
  local raw_path = args.path or args.file
  if not bufnr and raw_path then
    local filepath, err = buffer_io.resolve_path(raw_path)
    if not filepath then
      error(err)
    end
    local ensured, buf_err = buffer_io.ensure_buffer(filepath, { display_path = raw_path })
    if not ensured then
      error(buf_err)
    end
    bufnr = ensured
  end
  bufnr = bufnr or util.code_buf()
  local col = math.max(0, (args.column or 1) - 1)
  local win = util.show_buffer_in_code_window(bufnr, args.line, col, { focus = false })
  local actual_line, actual_col = args.line, col
  if win and vim.api.nvim_win_is_valid(win) then
    local pos = vim.api.nvim_win_get_cursor(win)
    actual_line, actual_col = pos[1], pos[2]
  end
  local rel = buffer_io.rel_path(vim.api.nvim_buf_get_name(bufnr))
  return string.format("Cursor -> %s:%d:%d", rel, actual_line, actual_col + 1)
end)

registry.register("search", {
  annotations = {
    title = "Search Buffer",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Search for text in the active code buffer (or specified buffer/file) and return matching lines. "
    .. "Literal match by default. With regex=true, defaults to Vim very-magic (\\v) so PCRE-style |, (), +, ? work without backslashes; pass flavor='vim' for classic Vim regex. "
    .. "Condensed and capped at `search_limit` by default.",
  inputSchema = {
    type = "object",
    properties = {
      pattern = {
        type = "string",
        description = "Text or regex pattern to search for",
      },
      regex = {
        type = "boolean",
        description = "Treat pattern as regex (uses very-magic \\v by default so | and () work). Default: false (literal match).",
      },
      flavor = {
        type = "string",
        enum = { "very_magic", "vim" },
        description = "Regex flavor when regex=true: 'very_magic' (default, PCRE-like |, (), +) or 'vim' (classic Vim regex).",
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
  elseif args.flavor ~= "vim" and not pattern:match("^\\[vVmM]") then
    pattern = "\\v" .. pattern
  end

  if ignore_case then
    pattern = "\\c" .. pattern
  end

  local verbose = args.verbose == true
  local matches = {}
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for i, line in ipairs(lines) do
    if vim.fn.match(line, pattern) >= 0 then
      local body = verbose and line or format.clip_line(vim.trim(line), nil, false)
      table.insert(matches, string.format("%d: %s", i, body))
    end
  end

  return format.join_capped(matches, {
    limit = args.limit,
    default_limit = format.cfg().search_limit,
    verbose = verbose,
    empty = "No matches",
    hint = "narrow pattern or pass limit/verbose=true",
  })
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
  if type(args.mark) ~= "string" or not args.mark:match("^[a-zA-Z]$") then
    error("Invalid mark name '" .. tostring(args.mark) .. "': must be a single letter a-z (local) or A-Z (global)")
  end
  local bufnr, cur_line = util.code_cursor(args.buffer)
  local line = args.line or cur_line
  local col = args.column or 0
  local ok = vim.api.nvim_buf_set_mark(bufnr, args.mark, line, col, {})
  if not ok then
    error(string.format("Failed to set mark '%s' at L%d:%d", args.mark, line, col))
  end
  return string.format("Mark '%s' -> L%d:%d", args.mark, line, col)
end)

registry.register("mark_get", {
  annotations = {
    title = "Get Marks",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get set marks and their positions in the active code buffer",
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
  local lines = {}
  local all_marks = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"

  for i = 1, #all_marks do
    local mark = all_marks:sub(i, i)
    local pos = vim.api.nvim_buf_get_mark(bufnr, mark)
    if pos[1] > 0 then
      table.insert(lines, string.format("%s -> L%d:%d", mark, pos[1], pos[2]))
    end
  end

  if #lines == 0 then
    return "No marks set"
  end
  return table.concat(lines, "\n")
end)
