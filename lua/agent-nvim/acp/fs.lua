--- ACP fs/* handlers — the editor side of the ACP filesystem methods.
---
--- Proxied through `agent-nvim.buffer_io` so both reads and writes operate on
--- live Neovim buffers (honoring unsaved in-memory edits and `buflisted`
--- configuration) rather than bypassing editor state on disk.

local buffer_io = require("agent-nvim.buffer_io")

local M = {}

local function slice_lines(lines, start_line, limit)
  local total = #lines
  local start_idx = start_line or 1
  if start_idx < 1 then
    start_idx = 1
  end
  local end_idx = limit and (start_idx + limit - 1) or total
  if end_idx > total then
    end_idx = total
  end
  if start_idx > total then
    return "", total
  end
  local sliced = {}
  for i = start_idx, end_idx do
    table.insert(sliced, lines[i])
  end
  return table.concat(sliced, "\n"), total
end

--- fs/read_text_file handler. params: { sessionId, path, line?, limit? }.
function M.read_text_file(params, respond)
  local path = params and params.path
  if type(path) ~= "string" or path == "" then
    respond({ code = -32602, message = "fs/read_text_file: missing path" }, true)
    return
  end
  if path:sub(1, 1) ~= "/" then
    respond({ code = -32602, message = "fs/read_text_file: path must be absolute" }, true)
    return
  end

  local bufnr, err = buffer_io.ensure_buffer(path, { display_path = path })
  if not bufnr then
    respond({ code = -32000, message = err or ("file not found: " .. path) }, true)
    return
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local sliced = slice_lines(lines, params.line, params.limit)
  respond({ content = sliced })
end

local function apply_buffer_write(path, new_lines, respond)
  local bufnr, err = buffer_io.ensure_buffer(path, { create = true, display_path = path })
  if not bufnr then
    respond({ code = -32000, message = err or ("cannot open buffer for write: " .. path) }, true)
    return
  end

  local ok, write_err = pcall(function()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, new_lines)
    buffer_io.save_buffer(bufnr, path)
  end)
  if not ok then
    respond({ code = -32000, message = "write failed: " .. tostring(write_err) }, true)
    return
  end

  respond(vim.NIL)
end

--- fs/write_text_file handler. params: { sessionId, path, content }.
function M.write_text_file(params, respond)
  local path = params and params.path
  local content = params and params.content
  if type(path) ~= "string" or path == "" then
    respond({ code = -32602, message = "fs/write_text_file: missing path" }, true)
    return
  end
  if type(content) ~= "string" then
    respond({ code = -32602, message = "fs/write_text_file: missing content" }, true)
    return
  end

  local cfg = require("agent-nvim").config or {}
  local new_lines = buffer_io.string_to_lines(content)
  local existing_buf = buffer_io.find_open_buffer(path)
  local uv = vim.uv or vim.loop
  local exists = (existing_buf ~= nil) or (uv.fs_stat(path) ~= nil)

  if not cfg.review_edits or not exists then
    apply_buffer_write(path, new_lines, respond)
    return
  end

  vim.schedule(function()
    local util = require("agent-nvim.util")
    local bufnr, err = buffer_io.ensure_buffer(path, { create = true, display_path = path })
    if not bufnr then
      respond({ code = -32000, message = err or ("cannot open: " .. path) }, true)
      return
    end

    -- Interactive diff review needs user keymaps in the code window.
    util.show_buffer_in_code_window(bufnr, 1, 0, { focus = true })
    local old_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local review = require("agent-nvim.review")

    review.show_diff(bufnr, 1, old_lines, new_lines, function(decision, reason)
      if decision == "accept" then
        apply_buffer_write(path, new_lines, respond)
      elseif decision == "reject" then
        local msg = reason and ("user rejected: " .. reason) or "user rejected the write"
        respond({ code = -32000, message = msg }, true)
      else
        respond({ code = -32000, message = "user took over editing manually" }, true)
      end
    end)
  end)
end

return M
