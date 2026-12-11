local registry = require("agent-nvim.mcp.registry")
local buffer_io = require("agent-nvim.buffer_io")
local util = require("agent-nvim.util")

local SYMBOL_KINDS = {
  [1] = "File",
  [2] = "Module",
  [3] = "Namespace",
  [4] = "Package",
  [5] = "Class",
  [6] = "Method",
  [7] = "Property",
  [8] = "Field",
  [9] = "Constructor",
  [10] = "Enum",
  [11] = "Interface",
  [12] = "Function",
  [13] = "Variable",
  [14] = "Constant",
  [15] = "String",
  [16] = "Number",
  [17] = "Boolean",
  [18] = "Array",
  [19] = "Object",
  [20] = "Key",
  [21] = "Null",
  [22] = "EnumMember",
  [23] = "Struct",
  [24] = "Event",
  [25] = "Operator",
  [26] = "TypeParameter",
}

local function resolve_lsp_target(args)
  args = args or {}
  local bufnr = args.buffer
  if not bufnr and (args.path or args.file) then
    local raw = args.path or args.file
    local filepath, err = buffer_io.resolve_path(raw)
    if not filepath then
      error(err)
    end
    local ensured, buf_err = buffer_io.ensure_buffer(filepath, { display_path = raw })
    if not ensured then
      error(buf_err)
    end
    bufnr = ensured
  end
  local target_buf, cur_line, cur_col = util.code_cursor(bufnr)
  local line = args.line or cur_line
  local col = args.column and math.max(0, args.column - 1) or cur_col
  return target_buf, line, col
end

local function get_offset_encoding(bufnr)
  local clients = vim.lsp.get_clients({ bufnr = bufnr })
  if clients[1] then
    return clients[1].offset_encoding or "utf-16"
  end
  return "utf-16"
end

local function make_position_params(bufnr, line_1idx, byte_col_0idx)
  local enc = get_offset_encoding(bufnr)
  local lnum = math.max(0, line_1idx - 1)
  local line_text = vim.api.nvim_buf_get_lines(bufnr, lnum, lnum + 1, false)[1] or ""
  local clamped_byte = math.max(0, math.min(byte_col_0idx, #line_text))
  local char_idx = clamped_byte
  if vim.str_utfindex then
    local ok, idx = pcall(vim.str_utfindex, line_text, enc, clamped_byte)
    if ok and idx then
      char_idx = idx
    end
  end
  return {
    textDocument = vim.lsp.util.make_text_document_params(bufnr),
    position = { line = lnum, character = char_idx },
  }
end

registry.register("lsp_get_clients", {
  annotations = {
    title = "List LSP Clients",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "List active LSP clients attached to the active code buffer (or specified path/buffer)",
  inputSchema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "Optional file path to check LSP clients for.",
      },
      buffer = {
        type = "integer",
        description = "Optional buffer number.",
      },
    },
  },
}, function(args)
  local bufnr = resolve_lsp_target(args)
  local clients = vim.lsp.get_clients({ bufnr = bufnr })
  local result = {}

  for _, client in ipairs(clients) do
    table.insert(result, {
      id = client.id,
      name = client.name,
      root_dir = client.config.root_dir,
      filetypes = client.config.filetypes or {}, ---@diagnostic disable-line: undefined-field
    })
  end

  return vim.json.encode(result)
end)

registry.register("lsp_goto_definition", {
  annotations = {
    title = "Go to Definition",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Go to the definition of the symbol under the cursor or at a given position",
  inputSchema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "Optional file path containing the symbol. Default: active code buffer.",
      },
      buffer = {
        type = "integer",
        description = "Optional buffer number.",
      },
      line = {
        type = "integer",
        description = "Line number (1-indexed). Default: code cursor line.",
      },
      column = {
        type = "integer",
        description = "Column (1-indexed). Default: code cursor column.",
      },
    },
  },
}, function(args)
  local bufnr, line, col = resolve_lsp_target(args)
  local params = make_position_params(bufnr, line, col)
  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/definition", params, 5000)

  if not results then
    return "No definition found (no LSP response)"
  end

  local locations = {}
  for _, server_result in pairs(results) do
    if server_result.result then
      local items = server_result.result
      if items.uri or items.targetUri then
        items = { items }
      end
      for _, item in ipairs(items) do
        local uri = item.uri or item.targetUri
        local range = item.range or item.targetSelectionRange
        if uri and range then
          local fname = vim.uri_to_fname(uri)
          table.insert(locations, {
            file = buffer_io.rel_path(fname),
            abs_file = fname,
            line = range.start.line + 1,
            column = range.start.character + 1,
          })
        end
      end
    end
  end

  if #locations > 0 then
    local def_buf = buffer_io.ensure_buffer(locations[1].abs_file, { display_path = locations[1].file })
    if def_buf then
      util.show_buffer_in_code_window(def_buf, locations[1].line, locations[1].column - 1, { focus = false })
    end
    for _, loc in ipairs(locations) do
      loc.abs_file = nil
    end
  end

  return vim.json.encode(locations)
end)

registry.register("lsp_references", {
  annotations = {
    title = "Find References",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Find all references to the symbol at a position in the active code buffer (or specified path)",
  inputSchema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "Optional file path containing the symbol. Default: active code buffer.",
      },
      buffer = {
        type = "integer",
        description = "Optional buffer number.",
      },
      line = {
        type = "integer",
        description = "Line number (1-indexed). Default: code cursor line.",
      },
      column = {
        type = "integer",
        description = "Column (1-indexed). Default: code cursor column.",
      },
    },
  },
}, function(args)
  local bufnr, line, col = resolve_lsp_target(args)
  local params = make_position_params(bufnr, line, col)
  params.context = { includeDeclaration = true }
  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/references", params, 10000)

  if not results then
    return vim.json.encode({})
  end

  local locations = {}
  for _, server_result in pairs(results) do
    if server_result.result then
      for _, item in ipairs(server_result.result) do
        local uri = item.uri
        local range = item.range
        if uri and range then
          local file = vim.uri_to_fname(uri)
          local lnum = range.start.line + 1
          local col_num = range.start.character + 1
          local line_text = ""
          local ref_buf = buffer_io.ensure_buffer(file)
          if ref_buf and vim.api.nvim_buf_is_loaded(ref_buf) then
            local lines = vim.api.nvim_buf_get_lines(ref_buf, lnum - 1, lnum, false)
            line_text = lines[1] or ""
          end
          table.insert(locations, {
            file = buffer_io.rel_path(file),
            line = lnum,
            column = col_num,
            text = line_text,
          })
        end
      end
    end
  end

  return vim.json.encode(locations)
end)

registry.register("lsp_hover", {
  annotations = {
    title = "Get Hover Info",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get hover information (type info, docs) for the symbol at a position",
  inputSchema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "Optional file path. Default: active code buffer.",
      },
      buffer = {
        type = "integer",
        description = "Optional buffer number.",
      },
      line = {
        type = "integer",
        description = "Line number (1-indexed). Default: code cursor line.",
      },
      column = {
        type = "integer",
        description = "Column (1-indexed). Default: code cursor column.",
      },
    },
  },
}, function(args)
  local bufnr, line, col = resolve_lsp_target(args)
  local params = make_position_params(bufnr, line, col)
  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/hover", params, 5000)

  if not results then
    return "No hover info available"
  end

  for _, server_result in pairs(results) do
    if server_result.result and server_result.result.contents then
      local contents = server_result.result.contents
      if type(contents) == "string" then
        return contents
      elseif contents.value then
        return contents.value
      elseif type(contents) == "table" then
        local parts = {}
        for _, part in ipairs(contents) do
          if type(part) == "string" then
            table.insert(parts, part)
          elseif part.value then
            table.insert(parts, part.value)
          end
        end
        return table.concat(parts, "\n")
      end
    end
  end

  return "No hover info available"
end)

registry.register("lsp_symbols", {
  annotations = {
    title = "Document Symbols",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get document symbols (functions, classes, variables, etc.) from the active code buffer or specified file",
  inputSchema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "Optional file path. Default: active code buffer.",
      },
      buffer = {
        type = "integer",
        description = "Buffer number. Default: active code buffer.",
      },
    },
  },
}, function(args)
  local bufnr = resolve_lsp_target(args)
  local params = { textDocument = vim.lsp.util.make_text_document_params(bufnr) }
  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/documentSymbol", params, 5000)

  if not results then
    return vim.json.encode({})
  end

  local function flatten_symbols(symbols, parent_name)
    local flat = {}
    for _, sym in ipairs(symbols) do
      local name = sym.name
      if parent_name then
        name = parent_name .. "." .. name
      end
      local range = sym.range or (sym.location and sym.location.range)
      table.insert(flat, {
        name = name,
        kind = SYMBOL_KINDS[sym.kind] or "Unknown",
        line = range and (range.start.line + 1) or 0,
        end_line = range and (range["end"].line + 1) or 0,
      })
      if sym.children then
        vim.list_extend(flat, flatten_symbols(sym.children, sym.name))
      end
    end
    return flat
  end

  local all_symbols = {}
  for _, server_result in pairs(results) do
    if server_result.result then
      vim.list_extend(all_symbols, flatten_symbols(server_result.result, nil))
    end
  end

  return vim.json.encode(all_symbols)
end)

registry.register("lsp_workspace_symbols", {
  annotations = {
    title = "Workspace Symbols",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Search for symbols across the entire workspace/project",
  inputSchema = {
    type = "object",
    properties = {
      query = {
        type = "string",
        description = "Symbol name query (supports fuzzy matching depending on the LSP server)",
      },
    },
    required = { "query" },
  },
}, function(args)
  -- Pick a buffer that actually has an LSP client attached (never a chat/term buf).
  local bufnr = util.code_buf()
  if #vim.lsp.get_clients({ bufnr = bufnr }) == 0 then
    local any_clients = vim.lsp.get_clients()
    if any_clients[1] then
      for b in pairs(any_clients[1].attached_buffers or {}) do
        if vim.api.nvim_buf_is_valid(b) then
          bufnr = b
          break
        end
      end
    end
  end

  local params = { query = args.query }
  local results = vim.lsp.buf_request_sync(bufnr, "workspace/symbol", params, 10000)

  if not results then
    return vim.json.encode({})
  end

  local symbols = {}
  for _, server_result in pairs(results) do
    if server_result.result then
      for _, sym in ipairs(server_result.result) do
        local location = sym.location
        local uri = location and location.uri
        local range = location and location.range

        table.insert(symbols, {
          name = sym.name,
          kind = SYMBOL_KINDS[sym.kind] or "Unknown",
          file = uri and buffer_io.rel_path(vim.uri_to_fname(uri)) or "",
          line = range and (range.start.line + 1) or 0,
          container = sym.containerName or "",
        })
      end
    end
  end

  return vim.json.encode(symbols)
end)

registry.register("lsp_rename", {
  annotations = {
    title = "Rename Symbol",
    readOnlyHint = false,
    destructiveHint = true,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Rename a symbol across the project using LSP",
  inputSchema = {
    type = "object",
    properties = {
      new_name = {
        type = "string",
        description = "New name for the symbol",
      },
      path = {
        type = "string",
        description = "Optional file path. Default: active code buffer.",
      },
      buffer = {
        type = "integer",
        description = "Optional buffer number.",
      },
      line = {
        type = "integer",
        description = "Line of the symbol (1-indexed). Default: code cursor line.",
      },
      column = {
        type = "integer",
        description = "Column of the symbol (1-indexed). Default: code cursor column.",
      },
    },
    required = { "new_name" },
  },
}, function(args)
  local bufnr, line, col = resolve_lsp_target(args)
  local params = make_position_params(bufnr, line, col)
  params.newName = args.new_name

  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/rename", params, 10000)

  if not results then
    return "Rename failed: no LSP response"
  end

  for _, server_result in pairs(results) do
    if server_result.result then
      vim.lsp.util.apply_workspace_edit(server_result.result, get_offset_encoding(bufnr))
      local changes = server_result.result.changes or server_result.result.documentChanges
      local file_count = 0
      if changes then
        for _ in pairs(changes) do
          file_count = file_count + 1
        end
      end
      return string.format("Renamed to '%s' across %d file(s)", args.new_name, file_count)
    end
  end

  return "Rename failed"
end)

registry.register("lsp_code_actions", {
  annotations = {
    title = "Code Actions",
    readOnlyHint = false,
    destructiveHint = true,
    idempotentHint = false,
    openWorldHint = false,
  },
  description = "Get or apply available LSP code actions at a position",
  inputSchema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "Optional file path. Default: active code buffer.",
      },
      buffer = {
        type = "integer",
        description = "Optional buffer number.",
      },
      line = {
        type = "integer",
        description = "Line number (1-indexed). Default: code cursor line.",
      },
      apply_first = {
        type = "boolean",
        description = "Automatically apply the first available action. Default false.",
      },
    },
  },
}, function(args)
  local bufnr, line, col = resolve_lsp_target(args)
  local pos_params = make_position_params(bufnr, line, col)
  local params = {
    textDocument = pos_params.textDocument,
    range = { start = pos_params.position, ["end"] = pos_params.position },
    context = { diagnostics = vim.diagnostic.get(bufnr, { lnum = math.max(0, line - 1) }) },
  }

  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/codeAction", params, 5000)

  if not results then
    return vim.json.encode({})
  end

  local actions = {}
  for _, server_result in pairs(results) do
    if server_result.result then
      for _, action in ipairs(server_result.result) do
        table.insert(actions, {
          title = action.title,
          kind = action.kind,
        })
      end
    end
  end

  if args.apply_first and #actions > 0 then
    local win = util.show_buffer_in_code_window(bufnr, line, col, { focus = false })
    vim.api.nvim_win_call(win, function()
      vim.lsp.buf.code_action({
        apply = true,
        filter = function(a)
          return a.title == actions[1].title
        end,
      })
    end)
    return "Applied action: " .. actions[1].title
  end

  return vim.json.encode(actions)
end)
