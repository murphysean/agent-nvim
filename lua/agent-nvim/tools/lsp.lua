local registry = require("agent-nvim.mcp.registry")
local buffer_io = require("agent-nvim.buffer_io")
local util = require("agent-nvim.util")
local format = require("agent-nvim.tools.format")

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

local NOISY_SYMBOL_KINDS = {
  Variable = true,
  String = true,
  Number = true,
  Boolean = true,
  Array = true,
  Object = true,
  Key = true,
  Null = true,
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

--- Return a clear diagnostic message when no LSP client is attached to `bufnr`,
--- or nil when at least one client is attached.
--- When workspace LSP clients are already running (e.g. a newly opened file
--- whose FileType autocmd is still attaching), waits briefly before giving up.
local function check_lsp_attached(bufnr)
  local clients = vim.lsp.get_clients({ bufnr = bufnr })
  if #clients > 0 then
    return nil
  end
  local active = vim.lsp.get_clients()
  if #active > 0 then
    vim.wait(1500, function()
      return vim.api.nvim_buf_is_valid(bufnr) and #vim.lsp.get_clients({ bufnr = bufnr }) > 0
    end, 25)
    clients = vim.lsp.get_clients({ bufnr = bufnr })
    if #clients > 0 then
      return nil
    end
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  local rel = name ~= "" and buffer_io.rel_path(name) or ("[buf #" .. tostring(bufnr) .. "]")
  local ft = vim.bo[bufnr].filetype
  if ft == "" then
    ft = "none"
  end
  if #active > 0 then
    local names = {}
    for _, c in ipairs(active) do
      table.insert(names, c.name)
    end
    return string.format(
      "No LSP client attached to '%s' yet (filetype=%s; active workspace clients: %s — client may still be attaching, retry shortly or check :LspInfo).",
      rel,
      ft,
      table.concat(names, ", ")
    )
  end
  return string.format("No LSP client attached to '%s' (filetype=%s). Attach a client or check :LspInfo.", rel, ft)
end

--- Collect file paths touched by an LSP WorkspaceEdit and optionally save their
--- modified buffers to disk. Returns (files_rel, status_string).
local function finalize_workspace_edit(edit, should_save)
  local seen = {}
  local files = {}
  local function record_uri(uri)
    if type(uri) ~= "string" or seen[uri] then
      return
    end
    seen[uri] = true
    local fname = vim.uri_to_fname(uri)
    table.insert(files, { fname = fname, rel = buffer_io.rel_path(fname) })
  end

  if type(edit) == "table" then
    if type(edit.changes) == "table" then
      for uri in pairs(edit.changes) do
        record_uri(uri)
      end
    end
    if type(edit.documentChanges) == "table" then
      for _, dc in ipairs(edit.documentChanges) do
        if type(dc) == "table" then
          if dc.textDocument and dc.textDocument.uri then
            record_uri(dc.textDocument.uri)
          elseif dc.newUri then
            record_uri(dc.newUri)
          elseif dc.uri then
            record_uri(dc.uri)
          end
        end
      end
    end
  end

  local rels = {}
  local save_errors = {}
  for _, f in ipairs(files) do
    table.insert(rels, f.rel)
    if should_save then
      local b = vim.fn.bufnr(f.fname)
      if b ~= -1 and vim.api.nvim_buf_is_loaded(b) and vim.bo[b].modified then
        local ok_w, werr = pcall(vim.api.nvim_buf_call, b, function()
          vim.cmd("silent write")
        end)
        if not ok_w then
          table.insert(save_errors, f.rel .. ": " .. tostring(werr))
        end
      end
    end
  end

  local status = should_save and "saved" or "unsaved in buffers"
  if #save_errors > 0 then
    status = "save errors: " .. table.concat(save_errors, "; ")
  end
  return rels, status
end

--- Convert Neovim `vim.diagnostic.get` entries into spec-compliant LSP
--- `Diagnostic` objects so strict servers (e.g. rust-analyzer) accept
--- `textDocument/codeAction` `context.diagnostics`.
local function diagnostics_to_lsp(diags)
  if type(vim.lsp.diagnostic) == "table" and type(vim.lsp.diagnostic.from) == "function" then
    local ok, converted = pcall(vim.lsp.diagnostic.from, diags)
    if ok and type(converted) == "table" then
      return converted
    end
  end
  local out = {}
  for _, d in ipairs(diags or {}) do
    local lsp_diag = d.user_data and d.user_data.lsp
    if type(lsp_diag) == "table" and type(lsp_diag.range) == "table" then
      table.insert(out, lsp_diag)
    else
      local s_line = d.lnum or 0
      local s_col = d.col or 0
      local e_line = d.end_lnum or s_line
      local e_col = d.end_col or s_col
      local entry = {
        range = {
          start = { line = s_line, character = s_col },
          ["end"] = { line = e_line, character = e_col },
        },
        severity = d.severity,
        message = d.message or "",
      }
      if d.code ~= nil then
        entry.code = d.code
      end
      if d.source ~= nil then
        entry.source = d.source
      end
      table.insert(out, entry)
    end
  end
  return out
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
      verbose = {
        type = "boolean",
        description = "Include root_dir and filetypes list. Default false.",
      },
    },
  },
}, function(args)
  local bufnr = resolve_lsp_target(args)
  local clients = vim.lsp.get_clients({ bufnr = bufnr })
  if #clients == 0 and #vim.lsp.get_clients() > 0 then
    vim.wait(1000, function()
      return vim.api.nvim_buf_is_valid(bufnr) and #vim.lsp.get_clients({ bufnr = bufnr }) > 0
    end, 25)
    clients = vim.lsp.get_clients({ bufnr = bufnr })
  end
  if #clients == 0 then
    return "No active LSP clients"
  end

  local lines = {}
  for _, client in ipairs(clients) do
    if args.verbose then
      local fts = table.concat(client.config.filetypes or {}, ",") ---@diagnostic disable-line: undefined-field
      table.insert(
        lines,
        string.format("%s (id=%d) root=%s filetypes=[%s]", client.name, client.id, client.config.root_dir or "", fts)
      )
    else
      table.insert(lines, string.format("%s (id=%d)", client.name, client.id))
    end
  end

  return table.concat(lines, "\n")
end)

local function is_ident_char(ch)
  return ch ~= nil and ch ~= "" and ch:match("[%w_]") ~= nil
end

--- Inspect `line_text` around 0-indexed `col`. Returns:
---   on_ident (bool), snap_col_0idx (int|nil, if an identifier is within 2 cols),
---   nearby_hints (string[] like "'foo' at col 12")
local function inspect_position(line_text, col_0idx)
  local col1 = col_0idx + 1
  local ch = line_text:sub(col1, col1)
  if is_ident_char(ch) then
    return true, nil, {}
  end

  local idents = {}
  local pos = 1
  while true do
    local s, e = line_text:find("[%w_]+", pos)
    if not s then
      break
    end
    local dist = 0
    if col1 < s then
      dist = s - col1
    elseif col1 > e then
      dist = col1 - e
    end
    table.insert(idents, { name = line_text:sub(s, e), start1 = s, dist = dist })
    pos = e + 1
  end

  table.sort(idents, function(a, b)
    if a.dist ~= b.dist then
      return a.dist < b.dist
    end
    return a.start1 < b.start1
  end)

  local snap = nil
  if idents[1] and idents[1].dist <= 2 then
    snap = idents[1].start1 - 1
  end

  local hints = {}
  for i = 1, math.min(#idents, 3) do
    table.insert(hints, string.format("'%s' at col %d", idents[i].name, idents[i].start1))
  end
  return false, snap, hints
end

local function collect_definition_locations(results)
  local locations = {}
  for _, server_result in pairs(results or {}) do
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
  return locations
end

local function read_preceding_doc_comments(bufnr, def_line_1idx)
  if not bufnr or not vim.api.nvim_buf_is_loaded(bufnr) or not def_line_1idx or def_line_1idx <= 1 then
    return nil
  end
  local start_row = math.max(0, def_line_1idx - 16)
  local lines = vim.api.nvim_buf_get_lines(bufnr, start_row, def_line_1idx - 1, false)
  local docs = {}
  for i = #lines, 1, -1 do
    local t = vim.trim(lines[i])
    if
      t:match("^///")
      or t:match("^%-%-%-")
      or t:match("^//!")
      or t:match("^%s*%*")
      or t:match("^/%*%*")
      or t:match("^#")
    then
      table.insert(docs, 1, lines[i])
    elseif t == "" and #docs == 0 then
      -- allow 1 blank line immediately above if needed? Stop on blank to stay precise.
      break
    else
      break
    end
  end
  if #docs == 0 then
    return nil
  end
  return table.concat(docs, "\n")
end

registry.register("lsp_goto_definition", {
  annotations = {
    title = "Go to Definition",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Go to the definition of the symbol under the cursor or at a given position. Auto-snaps to an identifier within 2 columns and hints nearby symbols when on whitespace.",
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
  local line_text = vim.api.nvim_buf_get_lines(bufnr, math.max(0, line - 1), math.max(1, line), false)[1] or ""
  local on_ident, snap_col, nearby_hints = inspect_position(line_text, col)
  local no_lsp = check_lsp_attached(bufnr)
  if no_lsp then
    if not on_ident and snap_col == nil then
      local rel = buffer_io.rel_path(vim.api.nvim_buf_get_name(bufnr))
      local ch = line_text:sub(col + 1, col + 1)
      local char_desc = ch == "" and "end-of-line" or string.format("'%s'", ch)
      local hint = #nearby_hints > 0 and ("; nearby symbols on L" .. line .. ": " .. table.concat(nearby_hints, ", "))
        or ""
      return string.format("No symbol at %s:%d:%d (on %s%s; %s)", rel, line, col + 1, char_desc, hint, no_lsp)
    end
    return no_lsp
  end

  local params = make_position_params(bufnr, line, col)
  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/definition", params, 5000)
  local locations = collect_definition_locations(results)

  if #locations == 0 and snap_col ~= nil then
    local snap_params = make_position_params(bufnr, line, snap_col)
    results = vim.lsp.buf_request_sync(bufnr, "textDocument/definition", snap_params, 5000)
    locations = collect_definition_locations(results)
  end

  if #locations == 0 then
    local rel = buffer_io.rel_path(vim.api.nvim_buf_get_name(bufnr))
    if not on_ident then
      local ch = line_text:sub(col + 1, col + 1)
      local char_desc = ch == "" and "end-of-line" or string.format("'%s'", ch)
      local hint = #nearby_hints > 0 and ("; nearby symbols on L" .. line .. ": " .. table.concat(nearby_hints, ", "))
        or ""
      return string.format("No symbol at %s:%d:%d (on %s%s)", rel, line, col + 1, char_desc, hint)
    end
    if not results then
      return "No definition found (no LSP response)"
    end
    return string.format("No definition found at %s:%d:%d", rel, line, col + 1)
  end

  local first_buf = buffer_io.ensure_buffer(locations[1].abs_file, { display_path = locations[1].file })
  if first_buf then
    util.show_buffer_in_code_window(first_buf, locations[1].line, locations[1].column - 1, { focus = false })
  end

  local out = {}
  for _, loc in ipairs(locations) do
    local b = buffer_io.ensure_buffer(loc.abs_file, { display_path = loc.file })
    local preview = ""
    if b and vim.api.nvim_buf_is_loaded(b) then
      local l = vim.api.nvim_buf_get_lines(b, loc.line - 1, loc.line, false)[1]
      if l and vim.trim(l) ~= "" then
        preview = ": " .. format.clip_line(vim.trim(l), nil, false)
      end
    end
    table.insert(out, string.format("%s:%d:%d%s", loc.file, loc.line, loc.column, preview))
  end

  return table.concat(out, "\n")
end)

registry.register("lsp_references", {
  annotations = {
    title = "Find References",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Find references to the symbol at a position (condensed `path:line:col: text`, capped at `search_limit` by default).",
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
      limit = {
        type = "integer",
        description = "Maximum references to return. Default: config.tools.search_limit (50).",
      },
      verbose = {
        type = "boolean",
        description = "Return all references without clipping line previews. Default false.",
      },
    },
  },
}, function(args)
  local bufnr, line, col = resolve_lsp_target(args)
  local no_lsp = check_lsp_attached(bufnr)
  if no_lsp then
    return no_lsp
  end
  local params = make_position_params(bufnr, line, col)
  params.context = { includeDeclaration = true }
  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/references", params, 10000)

  if not results then
    return "No references found"
  end

  local verbose = args.verbose == true
  local lines = {}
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
            local raw = vim.api.nvim_buf_get_lines(ref_buf, lnum - 1, lnum, false)[1] or ""
            line_text = verbose and raw or format.clip_line(vim.trim(raw), nil, false)
          end
          local rel = buffer_io.rel_path(file)
          if line_text ~= "" then
            table.insert(lines, string.format("%s:%d:%d: %s", rel, lnum, col_num, line_text))
          else
            table.insert(lines, string.format("%s:%d:%d", rel, lnum, col_num))
          end
        end
      end
    end
  end

  return format.join_capped(lines, {
    limit = args.limit,
    default_limit = format.cfg().search_limit,
    verbose = verbose,
    empty = "No references found",
    hint = "pass limit or verbose=true for all references",
  })
end)

registry.register("lsp_hover", {
  annotations = {
    title = "Get Hover Info",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get hover information (type signature and docs) for the symbol at a position. Capped at `hover_max_lines` unless verbose=true.",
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
      verbose = {
        type = "boolean",
        description = "Return full untruncated hover documentation. Default false.",
      },
    },
  },
}, function(args)
  local bufnr, line, col = resolve_lsp_target(args)
  local no_lsp = check_lsp_attached(bufnr)
  if no_lsp then
    return no_lsp
  end
  local params = make_position_params(bufnr, line, col)
  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/hover", params, 5000)

  if not results then
    return "No hover info available"
  end

  local text = nil
  for _, server_result in pairs(results) do
    if server_result.result and server_result.result.contents then
      local contents = server_result.result.contents
      if type(contents) == "string" then
        text = contents
        break
      elseif contents.value then
        text = contents.value
        break
      elseif type(contents) == "table" then
        local parts = {}
        for _, part in ipairs(contents) do
          if type(part) == "string" then
            table.insert(parts, part)
          elseif part.value then
            table.insert(parts, part.value)
          end
        end
        text = table.concat(parts, "\n")
        break
      end
    end
  end

  if not text or vim.trim(text) == "" then
    return "No hover info available"
  end

  -- Strip markdown fence wrappers so hover reads cleanly in tool cards and
  -- plain text output, collapsing redundant blank lines.
  local cleaned = {}
  local prev_blank = false
  for _, l in ipairs(vim.split(vim.trim(text), "\n", { plain = true })) do
    if not l:match("^%s*```") then
      local is_blank = l:match("^%s*$") ~= nil
      if not (is_blank and prev_blank) then
        table.insert(cleaned, l)
      end
      prev_blank = is_blank
    end
  end

  -- If the LSP hover only returned a short signature/size (e.g. rust-analyzer
  -- omitting doc prose), append preceding doc-comment lines from its definition.
  if #cleaned <= 4 then
    local def_res = vim.lsp.buf_request_sync(bufnr, "textDocument/definition", params, 1500)
    local locs = collect_definition_locations(def_res)
    if locs[1] then
      local def_buf = buffer_io.ensure_buffer(locs[1].abs_file, { display_path = locs[1].file })
      local doc_block = read_preceding_doc_comments(def_buf, locs[1].line)
      if doc_block then
        table.insert(cleaned, "---")
        for _, dl in ipairs(vim.split(doc_block, "\n", { plain = true })) do
          table.insert(cleaned, dl)
        end
      end
    end
  end

  return format.join_capped(cleaned, {
    default_limit = format.cfg().hover_max_lines,
    verbose = args.verbose == true,
    hint = "pass verbose=true for full hover docs",
  })
end)

registry.register("lsp_symbols", {
  annotations = {
    title = "Document Symbols",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get structural document symbols (functions, methods, classes, modules, constants) in condensed outline form. Pass verbose=true to include local variables/literals.",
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
      limit = {
        type = "integer",
        description = "Max symbols to return. Default: 100.",
      },
      verbose = {
        type = "boolean",
        description = "Include noisy inner symbol kinds (Variable, String, etc.) and disable cap. Default false.",
      },
    },
  },
}, function(args)
  local bufnr = resolve_lsp_target(args)
  local no_lsp = check_lsp_attached(bufnr)
  if no_lsp then
    return no_lsp
  end
  local params = { textDocument = vim.lsp.util.make_text_document_params(bufnr) }
  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/documentSymbol", params, 5000)

  if not results then
    return "No symbols found"
  end

  local verbose = args.verbose == true
  local function flatten_symbols(symbols, parent_name)
    local flat = {}
    for _, sym in ipairs(symbols) do
      local kind = SYMBOL_KINDS[sym.kind] or "Unknown"
      local name = sym.name
      if parent_name then
        name = parent_name .. "." .. name
      end
      local range = sym.range or (sym.location and sym.location.range)
      if verbose or not NOISY_SYMBOL_KINDS[kind] then
        local s_line = range and (range.start.line + 1) or 0
        local e_line = range and (range["end"].line + 1) or s_line
        local span = (e_line > s_line) and string.format("L%d-%d", s_line, e_line) or string.format("L%d", s_line)
        table.insert(flat, string.format("%s %s (%s)", kind, name, span))
      end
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

  return format.join_capped(all_symbols, {
    limit = args.limit,
    default_limit = 100,
    verbose = verbose,
    empty = "No symbols found",
    hint = "pass limit or verbose=true for all symbols",
  })
end)

registry.register("lsp_workspace_symbols", {
  annotations = {
    title = "Workspace Symbols",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Search for symbols across the workspace (`Kind name — path:line`, capped at `search_limit` by default).",
  inputSchema = {
    type = "object",
    properties = {
      query = {
        type = "string",
        description = "Symbol name query",
      },
      limit = {
        type = "integer",
        description = "Max symbols to return. Default: config.tools.search_limit (50).",
      },
      verbose = {
        type = "boolean",
        description = "Return all matching symbols uncapped. Default false.",
      },
    },
    required = { "query" },
  },
}, function(args)
  local any_clients = vim.lsp.get_clients()
  if #any_clients == 0 then
    return "No active LSP clients in workspace."
  end
  local bufnr = util.code_buf()
  if #vim.lsp.get_clients({ bufnr = bufnr }) == 0 then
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
    return "No workspace symbols found"
  end

  local lines = {}
  for _, server_result in pairs(results) do
    if server_result.result then
      for _, sym in ipairs(server_result.result) do
        local location = sym.location
        local uri = location and location.uri
        local range = location and location.range
        local kind = SYMBOL_KINDS[sym.kind] or "Symbol"
        local file = uri and buffer_io.rel_path(vim.uri_to_fname(uri)) or "?"
        local lnum = range and (range.start.line + 1) or 0
        local container = (sym.containerName and sym.containerName ~= "") and (" [" .. sym.containerName .. "]") or ""
        table.insert(lines, string.format("%s %s%s — %s:%d", kind, sym.name, container, file, lnum))
      end
    end
  end

  return format.join_capped(lines, {
    limit = args.limit,
    default_limit = format.cfg().search_limit,
    verbose = args.verbose == true,
    empty = "No workspace symbols found",
    hint = "narrow query or pass limit/verbose=true",
  })
end)

registry.register("lsp_rename", {
  annotations = {
    title = "Rename Symbol",
    readOnlyHint = false,
    destructiveHint = true,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Rename a symbol across the project using LSP. Saves modified buffers to disk by default (set save=false to leave unsaved in buffers).",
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
      save = {
        type = "boolean",
        description = "Write modified buffers to disk after applying the rename. Default true.",
      },
    },
    required = { "new_name" },
  },
}, function(args)
  local bufnr, line, col = resolve_lsp_target(args)
  local no_lsp = check_lsp_attached(bufnr)
  if no_lsp then
    return no_lsp
  end
  local params = make_position_params(bufnr, line, col)
  params.newName = args.new_name

  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/rename", params, 10000)

  if not results then
    return "Rename failed: no LSP response"
  end

  local should_save = args.save ~= false
  for client_id, server_result in pairs(results) do
    if server_result.result then
      local client = vim.lsp.get_client_by_id(client_id)
      local enc = (client and client.offset_encoding) or get_offset_encoding(bufnr)
      vim.lsp.util.apply_workspace_edit(server_result.result, enc)
      local rels, status = finalize_workspace_edit(server_result.result, should_save)
      local list = #rels > 0 and (": " .. table.concat(rels, ", ")) or ""
      return string.format("Renamed to '%s' across %d file(s) (%s)%s", args.new_name, #rels, status, list)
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
  description = "Get or apply available LSP code actions at a line/position (resolving deferred edits via codeAction/resolve when applying).",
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
        description = "Optional column (1-indexed). When omitted, spans the full line to capture all line-level quickfixes and refactors.",
      },
      end_line = {
        type = "integer",
        description = "Optional end line (1-indexed) for a multi-line range.",
      },
      apply = {
        type = "integer",
        description = "1-based index of the code action to apply.",
      },
      apply_first = {
        type = "boolean",
        description = "Automatically apply the first available action. Default false.",
      },
      save = {
        type = "boolean",
        description = "Write modified buffers to disk after applying a code action edit. Default true.",
      },
    },
  },
}, function(args)
  local bufnr, line, col = resolve_lsp_target(args)
  local no_lsp = check_lsp_attached(bufnr)
  if no_lsp then
    return no_lsp
  end

  local lnum = math.max(0, line - 1)
  local end_lnum = args.end_line and math.max(lnum, args.end_line - 1) or lnum
  local range
  if args.column ~= nil and args.end_line == nil then
    local pos_params = make_position_params(bufnr, line, col)
    range = { start = pos_params.position, ["end"] = pos_params.position }
  else
    local end_line_text = vim.api.nvim_buf_get_lines(bufnr, end_lnum, end_lnum + 1, false)[1] or ""
    local end_pos = make_position_params(bufnr, end_lnum + 1, #end_line_text).position
    range = {
      start = { line = lnum, character = 0 },
      ["end"] = end_pos,
    }
  end

  -- Collect diagnostics across the requested line range and convert to LSP shape.
  local raw_diags = {}
  for l = lnum, end_lnum do
    vim.list_extend(raw_diags, vim.diagnostic.get(bufnr, { lnum = l }))
  end

  local params = {
    textDocument = vim.lsp.util.make_text_document_params(bufnr),
    range = range,
    context = {
      diagnostics = diagnostics_to_lsp(raw_diags),
    },
  }

  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/codeAction", params, 5000)

  if not results then
    return "No code actions available"
  end

  local actions = {}
  local errors = {}
  for client_id, server_result in pairs(results) do
    if server_result.err then
      table.insert(errors, server_result.err.message or tostring(server_result.err))
    end
    if server_result.result then
      for _, action in ipairs(server_result.result) do
        table.insert(actions, {
          client_id = client_id,
          raw = action,
          title = action.title or "(untitled)",
          kind = action.kind,
        })
      end
    end
  end

  if #actions == 0 then
    if #errors > 0 then
      return "No code actions available (LSP error: " .. table.concat(errors, "; ") .. ")"
    end
    return "No code actions available"
  end

  local apply_idx = args.apply or (args.apply_first and 1 or nil)
  if apply_idx then
    local chosen = actions[apply_idx]
    if not chosen then
      return string.format("Invalid action index %d (1..%d available)", apply_idx, #actions)
    end
    local client = vim.lsp.get_client_by_id(chosen.client_id)
    local action = chosen.raw
    -- Resolve deferred edits via `codeAction/resolve` when supported.
    if not action.edit and client and client:supports_method("codeAction/resolve") then
      local resolved = client:request_sync("codeAction/resolve", action, 5000, bufnr)
      if resolved and resolved.result then
        action = resolved.result
      end
    end
    local enc = (client and client.offset_encoding) or get_offset_encoding(bufnr)
    local should_save = args.save ~= false
    local edit_suffix = ""
    if action.edit then
      vim.lsp.util.apply_workspace_edit(action.edit, enc)
      local rels, status = finalize_workspace_edit(action.edit, should_save)
      if #rels > 0 then
        edit_suffix = string.format(" (%s: %s)", status, table.concat(rels, ", "))
      end
    end
    if action.command then
      local cmd = type(action.command) == "table" and action.command or action
      if client and client:supports_method("workspace/executeCommand") then
        client:request_sync("workspace/executeCommand", {
          command = cmd.command,
          arguments = cmd.arguments,
        }, 5000, bufnr)
      end
    end
    return "Applied action: " .. chosen.title .. edit_suffix
  end

  local lines = {}
  for i, a in ipairs(actions) do
    local kind = a.kind and (" [" .. a.kind .. "]") or ""
    table.insert(lines, string.format("%d. %s%s", i, a.title, kind))
  end
  return table.concat(lines, "\n")
end)
