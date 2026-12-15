--- Markdown buffer presentation for completed code reviews.

local M = {}

local function buffer_name(record)
  local scope = record.scope or {}
  local name = scope.head_name or scope.head_ref or "review"
  name = name:gsub("[^%w%._%-]+", "-")
  return string.format("agent-review://%s-%s.md", name, record.id)
end

--- Open (or refresh) the editable review document buffer.
--- The buffer is never written automatically; `:w path` saves a copy.
function M.open(record, markdown)
  if not record then
    return nil, "missing review record"
  end
  markdown = markdown or record.review_markdown or ""
  record.review_markdown = markdown

  local buf = record.review_bufnr
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    buf = vim.api.nvim_create_buf(true, true)
    record.review_bufnr = buf
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "markdown"
    vim.bo[buf].modifiable = true
    vim.bo[buf].buflisted = true
    pcall(vim.api.nvim_buf_set_name, buf, buffer_name(record))
    vim.b[buf].agent_review_id = record.id
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(markdown, "\n", { plain = true }))
  vim.bo[buf].modified = false

  local util = require("agent-nvim.util")
  util.show_buffer_in_code_window(buf, 1, 0, { focus = true })
  return buf
end

return M
