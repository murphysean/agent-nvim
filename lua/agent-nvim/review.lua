local M = {}

local ns = vim.api.nvim_create_namespace("mcp_review")

local pending_review = nil
local review_queue = {}

local REVIEW_KEYS = { "a", "A", "r", "R", "e" }

local function footer_label()
  if #review_queue > 0 then
    return string.format(
      "─── [a]ccept  [A]lways  [r]eject  [R]eason  [e]dit  (+%d queued) ───",
      #review_queue
    )
  end
  return "─── [a]ccept  [A]lways  [r]eject  [R]eason  [e]dit ───"
end

local function refresh_active_footer()
  if not pending_review then
    return
  end
  local bufnr = pending_review.bufnr
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if pending_review.footer_id then
    pcall(vim.api.nvim_buf_del_extmark, bufnr, ns, pending_review.footer_id)
  end
  local max_row = math.max(0, vim.api.nvim_buf_line_count(bufnr) - 1)
  local footer_line = math.max(0, math.min(pending_review.footer_line or max_row, max_row))
  pending_review.footer_id = vim.api.nvim_buf_set_extmark(bufnr, ns, footer_line, 0, {
    virt_lines = { { { footer_label(), "McpReviewInfo" } } },
    virt_lines_above = true,
  })
end

local function setup_highlights()
  local ok, base46_colors = pcall(require, "base46.colors")
  local palette_ok, palette = pcall(function()
    return require("base46").get_theme_tb("base_30")
  end)

  if ok and palette_ok and palette then
    local mix = base46_colors.mix
    local green = palette.green or "#a3be8c"
    local vibrant_green = palette.vibrant_green or green
    local red = palette.red or "#cc6666"
    local baby_pink = palette.baby_pink or red
    local grey = palette.grey or "#888888"
    local bg = palette.black or "#1e1e1e"

    vim.api.nvim_set_hl(0, "McpReviewAdd", { bg = mix(green, bg, 80), fg = green })
    vim.api.nvim_set_hl(0, "McpReviewAddEmph", { bg = mix(green, bg, 65), fg = vibrant_green, bold = true })
    vim.api.nvim_set_hl(0, "McpReviewDel", { bg = mix(red, bg, 80) })
    vim.api.nvim_set_hl(0, "McpReviewDelEmph", { bg = mix(red, bg, 65), fg = baby_pink, bold = true })
    vim.api.nvim_set_hl(0, "McpReviewDelText", { fg = red })
    vim.api.nvim_set_hl(0, "McpReviewInfo", { fg = grey, italic = true })
    vim.api.nvim_set_hl(0, "McpReviewContext", { fg = mix(grey, bg, 50) })
  else
    vim.api.nvim_set_hl(0, "McpReviewAdd", { bg = "#1a3a1a", fg = "#a3be8c", default = true })
    vim.api.nvim_set_hl(0, "McpReviewAddEmph", { bg = "#2e5c2e", fg = "#b5cea8", bold = true, default = true })
    vim.api.nvim_set_hl(0, "McpReviewDel", { bg = "#3a1a1a", default = true })
    vim.api.nvim_set_hl(0, "McpReviewDelEmph", { bg = "#5a2d2d", fg = "#e8a3a3", bold = true, default = true })
    vim.api.nvim_set_hl(0, "McpReviewDelText", { fg = "#cc6666", default = true })
    vim.api.nvim_set_hl(0, "McpReviewInfo", { fg = "#888888", italic = true, default = true })
    vim.api.nvim_set_hl(0, "McpReviewContext", { fg = "#666666", default = true })
  end
end

setup_highlights()

local function intra_line_chunks(line, old_line, hl_base, hl_emph)
  if not old_line then
    return { { line, hl_emph } }
  end

  local min_len = math.min(#line, #old_line)
  local prefix_end = 0
  for i = 1, min_len do
    if line:sub(i, i) == old_line:sub(i, i) then
      prefix_end = i
    else
      break
    end
  end

  local suffix_start_line = #line + 1
  local suffix_start_old = #old_line + 1
  for i = 0, min_len - prefix_end - 1 do
    if line:sub(#line - i, #line - i) == old_line:sub(#old_line - i, #old_line - i) then
      suffix_start_line = #line - i
      suffix_start_old = #old_line - i
    else
      break
    end
  end

  if prefix_end >= suffix_start_line - 1 then
    return { { line, hl_base } }
  end

  local chunks = {}
  if prefix_end > 0 then
    table.insert(chunks, { line:sub(1, prefix_end), hl_base })
  end
  table.insert(chunks, { line:sub(prefix_end + 1, suffix_start_line - 1), hl_emph })
  if suffix_start_line <= #line then
    table.insert(chunks, { line:sub(suffix_start_line), hl_base })
  end
  return chunks
end

local function wrap_chunks(chunks, width)
  if width <= 0 then
    return { chunks }
  end
  local rows = {}
  local cur_row = {}
  local col = 0
  for _, chunk in ipairs(chunks) do
    local text, hl = chunk[1], chunk[2]
    while #text > 0 do
      local remaining = width - col
      if remaining <= 0 then
        table.insert(rows, cur_row)
        cur_row = {}
        col = 0
        remaining = width
      end
      if #text <= remaining then
        table.insert(cur_row, { text, hl })
        col = col + #text
        text = ""
      else
        table.insert(cur_row, { text:sub(1, remaining), hl })
        text = text:sub(remaining + 1)
        table.insert(rows, cur_row)
        cur_row = {}
        col = 0
      end
    end
  end
  if #cur_row > 0 then
    table.insert(rows, cur_row)
  end
  return rows
end

local function lcs(a, b)
  local m, n = #a, #b
  local dp = {}
  for i = 0, m do
    dp[i] = {}
    for j = 0, n do
      dp[i][j] = 0
    end
  end
  for i = 1, m do
    for j = 1, n do
      if a[i] == b[j] then
        dp[i][j] = dp[i - 1][j - 1] + 1
      else
        dp[i][j] = math.max(dp[i - 1][j], dp[i][j - 1])
      end
    end
  end
  local result = {}
  local i, j = m, n
  while i > 0 and j > 0 do
    if a[i] == b[j] then
      table.insert(result, 1, { old_idx = i, new_idx = j })
      i = i - 1
      j = j - 1
    elseif dp[i - 1][j] >= dp[i][j - 1] then
      i = i - 1
    else
      j = j - 1
    end
  end
  return result
end

local function compute_diff(old_lines, new_lines)
  local common = lcs(old_lines, new_lines)
  local hunks = {}
  local old_pos, new_pos = 1, 1

  for _, match in ipairs(common) do
    local oi, ni = match.old_idx, match.new_idx
    if oi > old_pos or ni > new_pos then
      table.insert(hunks, {
        type = "change",
        old_start = old_pos,
        old_lines = { unpack(old_lines, old_pos, oi - 1) },
        new_lines = { unpack(new_lines, new_pos, ni - 1) },
      })
    end
    table.insert(hunks, {
      type = "context",
      old_start = oi,
      line = old_lines[oi],
    })
    old_pos = oi + 1
    new_pos = ni + 1
  end

  if old_pos <= #old_lines or new_pos <= #new_lines then
    table.insert(hunks, {
      type = "change",
      old_start = old_pos,
      old_lines = { unpack(old_lines, old_pos) },
      new_lines = { unpack(new_lines, new_pos) },
    })
  end

  return hunks
end

local function render_diff_extmarks(bufnr, start_line, old_lines, new_lines, header_prefix, footer_text)
  local extmark_ids = {}
  local hunks = compute_diff(old_lines, new_lines)

  local removed_count = 0
  local added_count = 0
  for _, hunk in ipairs(hunks) do
    if hunk.type == "change" then
      removed_count = removed_count + #hunk.old_lines
      added_count = added_count + #hunk.new_lines
    end
  end

  local max_row = math.max(0, vim.api.nvim_buf_line_count(bufnr) - 1)
  local header_row = math.max(0, math.min(start_line - 1, max_row))
  local header_id = vim.api.nvim_buf_set_extmark(bufnr, ns, header_row, 0, {
    virt_lines = {
      {
        {
          string.format("─── %s: %d removed, %d added ───", header_prefix, removed_count, added_count),
          "McpReviewInfo",
        },
      },
    },
    virt_lines_above = true,
  })
  table.insert(extmark_ids, header_id)

  for _, hunk in ipairs(hunks) do
    if hunk.type == "context" then
      local lnum = math.max(0, math.min(start_line + hunk.old_start - 2, max_row))
      local id = vim.api.nvim_buf_set_extmark(bufnr, ns, lnum, 0, {
        sign_text = " ",
        sign_hl_group = "McpReviewContext",
      })
      table.insert(extmark_ids, id)
    elseif hunk.type == "change" then
      for i, _ in ipairs(hunk.old_lines) do
        local lnum = math.max(0, math.min(start_line + hunk.old_start + i - 3, max_row))
        local id = vim.api.nvim_buf_set_extmark(bufnr, ns, lnum, 0, {
          sign_text = "−",
          sign_hl_group = "McpReviewDelText",
          line_hl_group = "McpReviewDel",
        })
        table.insert(extmark_ids, id)

        local new_counterpart = hunk.new_lines[i]
        if new_counterpart then
          local buf_line = vim.api.nvim_buf_get_lines(bufnr, lnum, lnum + 1, false)[1] or ""
          local min_len = math.min(#buf_line, #new_counterpart)
          local prefix_end = 0
          for ci = 1, min_len do
            if buf_line:sub(ci, ci) == new_counterpart:sub(ci, ci) then
              prefix_end = ci
            else
              break
            end
          end
          local suffix_start_buf = #buf_line + 1
          for ci = 0, min_len - prefix_end - 1 do
            if
              buf_line:sub(#buf_line - ci, #buf_line - ci)
              == new_counterpart:sub(#new_counterpart - ci, #new_counterpart - ci)
            then
              suffix_start_buf = #buf_line - ci
            else
              break
            end
          end
          if prefix_end < suffix_start_buf - 1 then
            local emph_id = vim.api.nvim_buf_set_extmark(bufnr, ns, lnum, prefix_end, {
              end_col = suffix_start_buf - 1,
              hl_group = "McpReviewDelEmph",
            })
            table.insert(extmark_ids, emph_id)
          end
        end
      end

      if #hunk.new_lines > 0 then
        local virt = {}
        for ni, line in ipairs(hunk.new_lines) do
          local old_counterpart = hunk.old_lines[ni]
          local chunks = intra_line_chunks(line, old_counterpart, "McpReviewAdd", "McpReviewAddEmph")
          table.insert(virt, chunks)
        end
        local anchor = start_line + hunk.old_start + #hunk.old_lines - 3
        if #hunk.old_lines == 0 then
          anchor = start_line + hunk.old_start - 2
        end
        anchor = math.max(0, math.min(anchor, max_row))
        local id = vim.api.nvim_buf_set_extmark(bufnr, ns, anchor, 0, {
          virt_lines = virt,
        })
        table.insert(extmark_ids, id)
      end
    end
  end

  if footer_text then
    local last_old_line = start_line + #old_lines - 2
    local footer_line = math.max(0, math.min(last_old_line + 1, max_row))
    local footer_id = vim.api.nvim_buf_set_extmark(bufnr, ns, footer_line, 0, {
      virt_lines = { { { footer_text, "McpReviewInfo" } } },
      virt_lines_above = true,
    })
    table.insert(extmark_ids, footer_id)
  end

  return extmark_ids
end

--- Display a live non-blocking inline diff preview in `bufnr` (e.g. while a
--- client-side MRTR elicitation prompt is awaiting approval). Cleared via
--- `clear_preview(bufnr)` when the decision arrives.
function M.show_preview(bufnr, start_line, old_lines, new_lines)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
  render_diff_extmarks(
    bufnr,
    start_line,
    old_lines,
    new_lines,
    "MCP Proposed Edit",
    "─── awaiting approval ───"
  )
end

--- Clear any live diff preview extmarks from `bufnr`.
function M.clear_preview(bufnr)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
  end
end

local present_review

local function cleanup_active()
  local cur = pending_review
  if not cur then
    return nil
  end
  pending_review = nil
  if cur.bufnr and vim.api.nvim_buf_is_valid(cur.bufnr) then
    vim.api.nvim_buf_clear_namespace(cur.bufnr, ns, 0, -1)
    for _, key in ipairs(REVIEW_KEYS) do
      pcall(vim.keymap.del, "n", key, { buffer = cur.bufnr })
    end
  end
  if cur.progress_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, cur.progress_augroup)
  end
  pcall(vim.cmd, "echo ''")
  return cur
end

local function advance_queue()
  if pending_review or #review_queue == 0 then
    return
  end
  local next_entry = table.remove(review_queue, 1)
  local cfg = require("agent-nvim").config or {}
  if cfg.review_edits == false then
    if next_entry.on_decision then
      next_entry.on_decision("accept")
    end
    vim.schedule(advance_queue)
    return
  end
  if not next_entry.bufnr or not vim.api.nvim_buf_is_valid(next_entry.bufnr) then
    if next_entry.on_decision then
      next_entry.on_decision("reject", "Buffer closed before review")
    end
    vim.schedule(advance_queue)
    return
  end
  present_review(next_entry)
end

local function resolve_active(decision, reason)
  local cur = cleanup_active()
  if not cur then
    return false
  end
  if cur.on_decision then
    cur.on_decision(decision, reason)
  end
  vim.schedule(advance_queue)
  return true
end

present_review = function(entry)
  local bufnr = entry.bufnr
  local start_line = entry.start_line
  local old_lines = entry.old_lines
  local new_lines = entry.new_lines
  local on_decision = entry.on_decision
  local progress_fn = entry.progress_fn

  local util = require("agent-nvim.util")
  util.show_buffer_in_code_window(bufnr, start_line, 0, { focus = true })

  local max_row = math.max(0, vim.api.nvim_buf_line_count(bufnr) - 1)
  local extmark_ids = {}
  local hunks = compute_diff(old_lines, new_lines)

  local removed_count = 0
  local added_count = 0
  for _, hunk in ipairs(hunks) do
    if hunk.type == "change" then
      removed_count = removed_count + #hunk.old_lines
      added_count = added_count + #hunk.new_lines
    end
  end

  local header_row = math.max(0, math.min(start_line - 1, max_row))
  local header_id = vim.api.nvim_buf_set_extmark(bufnr, ns, header_row, 0, {
    virt_lines = {
      {
        {
          string.format("─── MCP Edit: %d removed, %d added ───", removed_count, added_count),
          "McpReviewInfo",
        },
      },
    },
    virt_lines_above = true,
  })
  table.insert(extmark_ids, header_id)

  for _, hunk in ipairs(hunks) do
    if hunk.type == "context" then
      local lnum = math.max(0, math.min(start_line + hunk.old_start - 2, max_row))
      local id = vim.api.nvim_buf_set_extmark(bufnr, ns, lnum, 0, {
        sign_text = " ",
        sign_hl_group = "McpReviewContext",
      })
      table.insert(extmark_ids, id)
    elseif hunk.type == "change" then
      for i, _ in ipairs(hunk.old_lines) do
        local lnum = math.max(0, math.min(start_line + hunk.old_start + i - 3, max_row))
        local id = vim.api.nvim_buf_set_extmark(bufnr, ns, lnum, 0, {
          sign_text = "−",
          sign_hl_group = "McpReviewDelText",
          line_hl_group = "McpReviewDel",
        })
        table.insert(extmark_ids, id)

        local new_counterpart = hunk.new_lines[i]
        if new_counterpart then
          local buf_line = vim.api.nvim_buf_get_lines(bufnr, lnum, lnum + 1, false)[1] or ""
          local min_len = math.min(#buf_line, #new_counterpart)
          local prefix_end = 0
          for ci = 1, min_len do
            if buf_line:sub(ci, ci) == new_counterpart:sub(ci, ci) then
              prefix_end = ci
            else
              break
            end
          end
          local suffix_start_buf = #buf_line + 1
          for ci = 0, min_len - prefix_end - 1 do
            if
              buf_line:sub(#buf_line - ci, #buf_line - ci)
              == new_counterpart:sub(#new_counterpart - ci, #new_counterpart - ci)
            then
              suffix_start_buf = #buf_line - ci
            else
              break
            end
          end
          if prefix_end < suffix_start_buf - 1 then
            local emph_id = vim.api.nvim_buf_set_extmark(bufnr, ns, lnum, prefix_end, {
              end_col = suffix_start_buf - 1,
              hl_group = "McpReviewDelEmph",
            })
            table.insert(extmark_ids, emph_id)
          end
        end
      end

      if #hunk.new_lines > 0 then
        local virt = {}
        local do_wrap = vim.wo.wrap
        local win_info = vim.fn.getwininfo(vim.api.nvim_get_current_win())[1]
        local textoff = win_info and win_info.textoff or 0
        local win_width = do_wrap and (vim.api.nvim_win_get_width(0) - textoff) or 0
        for ni, line in ipairs(hunk.new_lines) do
          local old_counterpart = hunk.old_lines[ni]
          local chunks = intra_line_chunks(line, old_counterpart, "McpReviewAdd", "McpReviewAddEmph")
          if do_wrap then
            local wrapped = wrap_chunks(chunks, win_width)
            for _, row in ipairs(wrapped) do
              table.insert(virt, row)
            end
          else
            table.insert(virt, chunks)
          end
        end
        local anchor = start_line + hunk.old_start + #hunk.old_lines - 3
        if #hunk.old_lines == 0 then
          anchor = start_line + hunk.old_start - 2
        end
        anchor = math.max(0, math.min(anchor, max_row))
        local id = vim.api.nvim_buf_set_extmark(bufnr, ns, anchor, 0, {
          virt_lines = virt,
        })
        table.insert(extmark_ids, id)
      end
    end
  end

  local last_old_line = start_line + #old_lines - 2
  local footer_line = math.max(0, math.min(last_old_line + 1, max_row))
  local footer_id = vim.api.nvim_buf_set_extmark(bufnr, ns, footer_line, 0, {
    virt_lines = { { { footer_label(), "McpReviewInfo" } } },
    virt_lines_above = true,
  })
  table.insert(extmark_ids, footer_id)

  -- Emit progress notifications if client provided a progressToken
  local progress_augroup = nil
  local function emit(msg)
    if progress_fn then
      progress_fn(msg)
    end
  end

  pending_review = {
    bufnr = bufnr,
    start_line = start_line,
    footer_line = footer_line,
    footer_id = footer_id,
    extmark_ids = extmark_ids,
    on_decision = on_decision,
    progress_augroup = nil,
  }

  emit("Awaiting user review")

  if progress_fn then
    progress_augroup = vim.api.nvim_create_augroup("McpReviewProgress", { clear = true })
    pending_review.progress_augroup = progress_augroup
    vim.api.nvim_create_autocmd("CursorHold", {
      group = progress_augroup,
      buffer = bufnr,
      callback = function()
        emit("User is reviewing changes")
      end,
    })
    vim.api.nvim_create_autocmd("FocusGained", {
      group = progress_augroup,
      callback = function()
        if pending_review and pending_review.bufnr == bufnr then
          emit("User returned to review")
        end
      end,
    })
    vim.api.nvim_create_autocmd("InsertEnter", {
      group = progress_augroup,
      buffer = bufnr,
      callback = function()
        emit("User is editing the buffer")
      end,
    })
  end

  local suffix = #review_queue > 0 and string.format(" (+%d queued)", #review_queue) or ""
  vim.notify("MCP: edit pending review — [a]ccept [A]lways [r]eject [R]eason [e]dit" .. suffix, vim.log.levels.INFO)

  vim.keymap.set("n", "a", function()
    M.accept()
  end, { buffer = bufnr, nowait = true, desc = "Accept MCP edit" })

  vim.keymap.set("n", "A", function()
    M.accept_all()
  end, { buffer = bufnr, nowait = true, desc = "Accept and auto-accept future edits" })

  vim.keymap.set("n", "r", function()
    M.reject()
  end, { buffer = bufnr, nowait = true, desc = "Reject MCP edit" })

  vim.keymap.set("n", "R", function()
    local cur = cleanup_active()
    if cur and cur.on_decision then
      vim.ui.input({ prompt = "Reject reason: " }, function(reason)
        if reason and reason ~= "" then
          cur.on_decision("reject", reason)
        else
          cur.on_decision("reject")
        end
        vim.schedule(advance_queue)
      end)
    else
      vim.schedule(advance_queue)
    end
  end, { buffer = bufnr, nowait = true, desc = "Reject MCP edit with reason" })

  vim.keymap.set("n", "e", function()
    M.edit()
  end, { buffer = bufnr, nowait = true, desc = "Edit MCP suggestion" })

  vim.cmd("redraw")
end

function M.show_diff(bufnr, start_line, old_lines, new_lines, on_decision, progress_fn)
  local entry = {
    bufnr = bufnr,
    start_line = start_line,
    old_lines = old_lines,
    new_lines = new_lines,
    on_decision = on_decision,
    progress_fn = progress_fn,
  }
  if pending_review then
    table.insert(review_queue, entry)
    if progress_fn then
      progress_fn("Queued for user review")
    end
    refresh_active_footer()
    vim.notify(string.format("MCP: edit queued for review (%d waiting)", #review_queue), vim.log.levels.INFO)
    return
  end
  present_review(entry)
end

--- Accept the currently active pending edit review (and advance the queue).
function M.accept()
  if not resolve_active("accept") then
    vim.notify("MCP: no pending edit review", vim.log.levels.WARN)
    return false
  end
  return true
end

--- Accept the active edit, disable further prompts this session, and auto-accept all queued edits.
function M.accept_all()
  require("agent-nvim").config.review_edits = false
  vim.notify("MCP: auto-accepting all future edits this session", vim.log.levels.INFO)
  if not resolve_active("accept") then
    vim.schedule(advance_queue)
    return false
  end
  return true
end

--- Reject the currently active pending edit review (with optional reason) and advance the queue.
function M.reject(reason)
  local r = (type(reason) == "string" and reason ~= "") and reason or nil
  if not resolve_active("reject", r) then
    vim.notify("MCP: no pending edit review", vim.log.levels.WARN)
    return false
  end
  return true
end

--- Open the active edit in "edit" mode (and advance the queue).
function M.edit()
  if not resolve_active("edit") then
    vim.notify("MCP: no pending edit review", vim.log.levels.WARN)
    return false
  end
  return true
end

--- Jump to the buffer and line of the currently active pending edit review.
function M.focus()
  if not pending_review or not vim.api.nvim_buf_is_valid(pending_review.bufnr) then
    vim.notify("MCP: no pending edit review", vim.log.levels.WARN)
    return false
  end
  require("agent-nvim.util").show_buffer_in_code_window(
    pending_review.bufnr,
    pending_review.start_line or 1,
    0,
    { focus = true }
  )
  return true
end

--- True when the review decision should be handed to the client instead of
--- the in-buffer keymaps.
---
--- Modern (2026-07-28) clients can be asked directly: the tool call answers
--- with `input_required` carrying an `elicitation/create`, the client prompts
--- its own user, and the retried call arrives with the decision. That is the
--- spec's replacement for server-initiated requests, and it is strictly better
--- than holding an HTTP request open while a human reads a diff.
---
--- Only clients that *declare* the `elicitation` capability are asked — the
--- spec forbids sending an input request the client cannot render — so legacy
--- peers and agents without elicitation keep the local keymap flow unchanged.
--- @param ctx table|nil request context
--- @return boolean
function M.review_via_client(ctx)
  local mrtr = require("agent-nvim.mcp.mrtr")
  local cfg = require("agent-nvim").config or {}
  if cfg.review_via_client == false then
    return false
  end
  if type(ctx) ~= "table" or ctx.era ~= "modern" then
    return false
  end
  return mrtr.client_supports(ctx, "elicitation")
end

--- The `inputRequests` entry that asks a client to approve a pending edit.
--- @param message string what is being asked, shown to the user
--- @return table
function M.approval_request(message)
  return {
    method = "elicitation/create",
    params = {
      mode = "form",
      message = message,
      requestedSchema = {
        type = "object",
        properties = {
          decision = {
            type = "string",
            title = "Apply this edit?",
            description = "accept writes the change to the buffer and saves the file; reject leaves it untouched",
            enum = { "accept", "reject" },
            enumNames = { "Accept", "Reject" },
            default = "accept",
          },
          reason = {
            type = "string",
            title = "Reason (optional)",
            description = "Passed back to the agent when you reject",
          },
        },
        required = { "decision" },
      },
    },
  }
end

--- Map an `ElicitResult` back to a local review decision.
--- @param response table|nil
--- @return "accept"|"reject"|nil decision, string|nil reason
function M.decision_from_response(response)
  if type(response) ~= "table" then
    return nil
  end
  if response.action == "accept" then
    local content = type(response.content) == "table" and response.content or {}
    if content.decision == "reject" then
      local reason = content.reason
      if type(reason) ~= "string" or reason == "" then
        reason = nil
      end
      return "reject", reason
    end
    return "accept"
  end
  -- `decline` and `cancel` both mean "do not apply this edit".
  return "reject", "declined by client"
end

--- The decision carried by an MRTR retry, if any.
--- @param responses table|nil `ctx.input_responses`
--- @param key string|nil defaults to "review"
--- @return "accept"|"reject"|nil decision, string|nil reason
function M.decision_from_responses(responses, key)
  if type(responses) ~= "table" then
    return nil
  end
  return M.decision_from_response(responses[key or "review"])
end

function M.has_pending()
  return pending_review ~= nil or #review_queue > 0
end

function M.pending_count()
  return (pending_review and 1 or 0) + #review_queue
end

function M.cancel()
  local cur = cleanup_active()
  local queued = review_queue
  review_queue = {}
  if cur and cur.on_decision then
    cur.on_decision("reject")
  end
  for _, entry in ipairs(queued) do
    if entry.on_decision then
      entry.on_decision("reject")
    end
  end
end

return M
