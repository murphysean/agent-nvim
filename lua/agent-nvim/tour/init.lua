--- Native Neovim interactive code tour runner.
---
--- Agents author a structured tour spec once (via `tour_start`) and hand it to
--- Neovim, which drives navigation (`]t` / `[t`), range highlights, inline
--- annotations, and a non-intrusive floating narration card locally at 0ms
--- latency — without burning an LLM round-trip on every step.

local M = {}

local ns = vim.api.nvim_create_namespace("agent_nvim_tour")

local state = {
  active = nil,
  card_buf = nil,
  card_win = nil,
  card_visible = true,
  code_win = nil,
  annotated_bufs = {},
  saved_maps = {},
  saved_qf = nil,
  augroup = nil,
  showing_summary = false,
}

local function setup_highlights()
  local ok, base46_colors = pcall(require, "base46.colors")
  local palette_ok, palette = pcall(function()
    return require("base46").get_theme_tb("base_30")
  end)

  if ok and palette_ok and palette then
    local mix = base46_colors.mix
    local blue = palette.blue or "#61afef"
    local yellow = palette.yellow or "#e5c07b"
    local purple = palette.purple or "#c678dd"
    local grey = palette.grey or "#888888"
    local bg = palette.black or "#1e1e1e"

    vim.api.nvim_set_hl(0, "McpTourRange", { bg = mix(blue, bg, 88) })
    vim.api.nvim_set_hl(0, "McpTourSign", { fg = blue, bold = true })
    vim.api.nvim_set_hl(0, "McpTourNote", { fg = blue, italic = true })
    vim.api.nvim_set_hl(0, "McpTourWarn", { fg = yellow, bold = true })
    vim.api.nvim_set_hl(0, "McpTourQuestion", { fg = purple, italic = true })
    vim.api.nvim_set_hl(0, "McpTourBorder", { fg = blue })
    vim.api.nvim_set_hl(0, "McpTourFooter", { fg = grey, italic = true })
  else
    vim.api.nvim_set_hl(0, "McpTourRange", { bg = "#1e2a3a", default = true })
    vim.api.nvim_set_hl(0, "McpTourSign", { fg = "#61afef", bold = true, default = true })
    vim.api.nvim_set_hl(0, "McpTourNote", { fg = "#61afef", italic = true, default = true })
    vim.api.nvim_set_hl(0, "McpTourWarn", { fg = "#e5c07b", bold = true, default = true })
    vim.api.nvim_set_hl(0, "McpTourQuestion", { fg = "#c678dd", italic = true, default = true })
    vim.api.nvim_set_hl(0, "McpTourBorder", { fg = "#61afef", default = true })
    vim.api.nvim_set_hl(0, "McpTourFooter", { fg = "#888888", italic = true, default = true })
  end
end

setup_highlights()

local function clear_annotations()
  for bufnr, _ in pairs(state.annotated_bufs) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
    end
  end
  state.annotated_bufs = {}
end

local function close_card_win()
  if state.card_win and vim.api.nvim_win_is_valid(state.card_win) then
    pcall(vim.api.nvim_win_close, state.card_win, true)
  end
  state.card_win = nil
end

local function destroy_card()
  close_card_win()
  if state.card_buf and vim.api.nvim_buf_is_valid(state.card_buf) then
    pcall(vim.api.nvim_buf_delete, state.card_buf, { force = true })
  end
  state.card_buf = nil
end

local function save_and_set_keymap(lhs, rhs, desc)
  local existing = vim.fn.maparg(lhs, "n", false, true)
  if type(existing) == "table" and next(existing) ~= nil then
    state.saved_maps[lhs] = existing
  else
    state.saved_maps[lhs] = false
  end
  vim.keymap.set("n", lhs, rhs, { silent = true, desc = desc })
end

local function restore_keymaps()
  for lhs, saved in pairs(state.saved_maps) do
    pcall(vim.keymap.del, "n", lhs)
    if type(saved) == "table" and saved.lhs then
      pcall(vim.fn.mapset, "n", false, saved)
    end
  end
  state.saved_maps = {}
end

local function resolve_path(file)
  if not file or file == "" then
    return nil
  end
  if vim.startswith(file, "/") or vim.startswith(file, "~") then
    return vim.fn.expand(file)
  end
  return vim.fn.fnamemodify(vim.fn.getcwd() .. "/" .. file, ":p")
end

local function normalize_text(s)
  if type(s) ~= "string" then
    return ""
  end
  s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
  -- LLMs occasionally double-escape newlines (`\\n`) inside JSON tool arguments,
  -- arriving as literal two-char `\n` sequences with no real newlines.
  if not s:find("\n", 1, true) and s:find("\\n", 1, true) then
    s = s:gsub("\\r\\n", "\n"):gsub("\\n", "\n"):gsub("\\t", "  ")
  end
  return s
end

local function normalize_stop(raw, idx)
  if type(raw) ~= "table" then
    return nil, string.format("stop %d must be a table", idx)
  end
  if type(raw.file) ~= "string" or raw.file == "" then
    return nil, string.format("stop %d missing 'file'", idx)
  end
  local start_line = tonumber(raw.start_line or raw.line) or 1
  if start_line < 1 then
    start_line = 1
  end
  local end_line = tonumber(raw.end_line) or start_line
  if end_line < start_line then
    end_line = start_line
  end
  local annotations = {}
  if type(raw.annotations) == "table" then
    for _, ann in ipairs(raw.annotations) do
      if type(ann) == "table" and type(ann.text) == "string" and ann.text ~= "" then
        table.insert(annotations, {
          line = math.max(1, tonumber(ann.line) or start_line),
          text = normalize_text(ann.text),
          kind = ann.kind or "note",
        })
      end
    end
  end
  return {
    title = (type(raw.title) == "string" and raw.title ~= "") and raw.title
      or string.format("%s:%d", vim.fn.fnamemodify(raw.file, ":t"), start_line),
    file = raw.file,
    start_line = start_line,
    end_line = end_line,
    narration = normalize_text(raw.narration),
    annotations = annotations,
  }
end

local function annotation_style(kind)
  if kind == "warn" or kind == "warning" then
    return "⚠ ", "McpTourWarn"
  elseif kind == "question" then
    return "? ", "McpTourQuestion"
  end
  return "▸ ", "McpTourNote"
end

local function render_stop_annotations(bufnr, stop)
  clear_annotations()
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if line_count == 0 then
    return
  end

  local s = math.max(1, math.min(stop.start_line, line_count))
  local e = math.max(s, math.min(stop.end_line, line_count))

  for lnum = s, e do
    vim.api.nvim_buf_set_extmark(bufnr, ns, lnum - 1, 0, {
      line_hl_group = "McpTourRange",
      sign_text = "▎",
      sign_hl_group = "McpTourSign",
      priority = 90,
    })
  end

  for _, ann in ipairs(stop.annotations or {}) do
    local row = math.max(0, math.min(ann.line - 1, line_count - 1))
    local icon, hl = annotation_style(ann.kind)
    local virt_lines = {}
    for line in (ann.text .. "\n"):gmatch("(.-)\n") do
      local prefix = #virt_lines == 0 and ("  " .. icon) or "    "
      table.insert(virt_lines, { { prefix .. line, hl } })
    end
    if #virt_lines > 0 then
      vim.api.nvim_buf_set_extmark(bufnr, ns, row, 0, {
        virt_lines = virt_lines,
        priority = 95,
      })
    end
  end

  state.annotated_bufs[bufnr] = true
end

local function ensure_card_buf()
  if state.card_buf and vim.api.nvim_buf_is_valid(state.card_buf) then
    return state.card_buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = false
  pcall(vim.api.nvim_buf_set_name, buf, "agent-tour://narration")

  local opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "n", function()
    M.next()
  end, vim.tbl_extend("force", opts, { desc = "Next tour stop" }))
  vim.keymap.set("n", "p", function()
    M.prev()
  end, vim.tbl_extend("force", opts, { desc = "Previous tour stop" }))
  vim.keymap.set("n", "l", function()
    M.list()
  end, vim.tbl_extend("force", opts, { desc = "List/jump tour stops" }))
  vim.keymap.set("n", "?", function()
    M.ask()
  end, vim.tbl_extend("force", opts, { desc = "Ask chat about current tour stop" }))
  vim.keymap.set("n", "q", function()
    M.close()
  end, vim.tbl_extend("force", opts, { desc = "Close code tour" }))
  vim.keymap.set("n", "<Esc>", function()
    if state.code_win and vim.api.nvim_win_is_valid(state.code_win) then
      vim.api.nvim_set_current_win(state.code_win)
    end
  end, vim.tbl_extend("force", opts, { desc = "Return focus to code window" }))

  state.card_buf = buf
  return buf
end

local function render_card()
  if not state.active then
    close_card_win()
    return
  end
  if not state.card_visible then
    close_card_win()
    return
  end

  local code_win = state.code_win
  if not code_win or not vim.api.nvim_win_is_valid(code_win) then
    code_win = require("agent-nvim.util").find_code_window()
    state.code_win = code_win
  end
  if not code_win or not vim.api.nvim_win_is_valid(code_win) then
    return
  end

  local buf = ensure_card_buf()
  local tour = state.active
  local total = #tour.stops
  local lines = {}
  local title_text

  if state.showing_summary then
    title_text = string.format(" %s · Summary (%d stops) ", tour.title, total)
    table.insert(lines, "# " .. tour.title)
    table.insert(lines, "")
    local body = (tour.summary and tour.summary ~= "") and tour.summary or "Tour complete."
    for l in (body .. "\n"):gmatch("(.-)\n") do
      table.insert(lines, l)
    end
  else
    local stop = tour.stops[tour.index]
    title_text = string.format(" Stop %d/%d · %s ", tour.index, total, stop.title)
    local range = stop.end_line > stop.start_line
        and string.format("%s:%d-%d", stop.file, stop.start_line, stop.end_line)
      or string.format("%s:%d", stop.file, stop.start_line)
    table.insert(lines, string.format("**%s** (`%s`)", stop.title, range))
    if stop.narration ~= "" then
      table.insert(lines, "")
      for l in (stop.narration .. "\n"):gmatch("(.-)\n") do
        table.insert(lines, l)
      end
    end
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  local win_w = vim.api.nvim_win_get_width(code_win)
  local win_h = vim.api.nvim_win_get_height(code_win)
  local width_cap = state.showing_summary and 76 or 62
  local width_ratio = state.showing_summary and 0.6 or 0.45
  local card_w = math.max(32, math.min(width_cap, math.floor(win_w * width_ratio)))
  if card_w > win_w - 4 then
    card_w = math.max(20, win_w - 4)
  end

  -- Estimate wrapped line count so the card hugs short narrations cleanly.
  local wrapped_rows = 0
  local inner_w = math.max(16, card_w - 2)
  for _, l in ipairs(lines) do
    local len = vim.fn.strdisplaywidth(l)
    wrapped_rows = wrapped_rows + math.max(1, math.ceil(len / inner_w))
  end
  local height_cap = state.showing_summary and 28 or 18
  local height_ratio = state.showing_summary and 0.65 or 0.45
  local max_h = math.max(4, math.min(height_cap, math.floor(win_h * height_ratio)))
  local card_h = math.max(3, math.min(max_h, wrapped_rows))

  local win_cfg = {
    relative = "win",
    win = code_win,
    anchor = "NE",
    row = 1,
    col = math.max(1, win_w - 1),
    width = card_w,
    height = card_h,
    style = "minimal",
    border = "rounded",
    title = title_text,
    title_pos = "left",
    footer = " ]t next · [t prev · l list · ? ask · q close ",
    footer_pos = "right",
    zindex = 45,
    focusable = true,
  }

  if state.card_win and vim.api.nvim_win_is_valid(state.card_win) then
    pcall(vim.api.nvim_win_set_config, state.card_win, win_cfg)
  else
    local ok_win, win = pcall(vim.api.nvim_open_win, buf, false, win_cfg)
    if ok_win and win then
      state.card_win = win
      vim.wo[win].wrap = true
      vim.wo[win].linebreak = true
      vim.wo[win].conceallevel = 2
      vim.wo[win].winhighlight = "FloatBorder:McpTourBorder,FloatFooter:McpTourFooter"
      require("agent-nvim.util").set_window_role(win, "tour")
    end
  end
end

local function populate_quickfix(tour)
  local ok_prev, prev = pcall(vim.fn.getqflist, { all = 1 })
  if ok_prev and type(prev) == "table" then
    state.saved_qf = prev
  end
  local items = {}
  for i, stop in ipairs(tour.stops) do
    table.insert(items, {
      filename = resolve_path(stop.file) or stop.file,
      lnum = stop.start_line,
      col = 1,
      text = string.format("[%d/%d] %s", i, #tour.stops, stop.title),
    })
  end
  pcall(vim.fn.setqflist, {}, "r", { title = "Tour: " .. tour.title, items = items })
end

--- Start a new interactive code tour from `spec`.
--- @param spec table `{ title?: string, summary?: string, base_ref?: string, review_id?: string, stops: table[] }`
--- @return table|nil result, string|nil err
function M.start(spec)
  if type(spec) ~= "table" then
    return nil, "tour spec must be a table"
  end
  if type(spec.stops) ~= "table" or #spec.stops == 0 then
    return nil, "tour spec must include a non-empty 'stops' array"
  end

  local stops = {}
  for i, raw in ipairs(spec.stops) do
    local s, err = normalize_stop(raw, i)
    if not s then
      return nil, err
    end
    table.insert(stops, s)
  end

  if state.active then
    M.close()
  end

  state.active = {
    title = (type(spec.title) == "string" and spec.title ~= "") and spec.title or "Code Tour",
    summary = normalize_text(spec.summary),
    base_ref = type(spec.base_ref) == "string" and spec.base_ref or nil,
    review_id = type(spec.review_id) == "string" and spec.review_id ~= "" and spec.review_id or nil,
    stops = stops,
    index = 1,
  }
  state.card_visible = true
  state.showing_summary = false

  populate_quickfix(state.active)

  save_and_set_keymap("]t", function()
    M.next()
  end, "Next agent-nvim tour stop")
  save_and_set_keymap("[t", function()
    M.prev()
  end, "Previous agent-nvim tour stop")

  state.augroup = vim.api.nvim_create_augroup("AgentNvimTour", { clear = true })
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
    group = state.augroup,
    callback = function()
      if state.active and state.card_visible then
        vim.schedule(render_card)
      end
    end,
  })

  local ok_go, go_err = M.goto_stop(1)
  if not ok_go then
    M.close()
    return nil, go_err
  end

  if state.active.review_id then
    local review_sessions = require("agent-nvim.review_sessions")
    local record = review_sessions.get(state.active.review_id)
    if record then
      record.tour_started = true
      record.tour = {
        title = state.active.title,
        base_ref = state.active.base_ref,
        stops = stops,
        summary = state.active.summary,
      }
    end
  end

  return {
    title = state.active.title,
    total_stops = #stops,
    current_stop = 1,
    file = stops[1].file,
  }
end

--- Jump to a 1-based stop index in the active tour.
function M.goto_stop(idx)
  if not state.active then
    return false, "no active tour"
  end
  local tour = state.active
  local total = #tour.stops
  idx = tonumber(idx)
  if not idx or idx < 1 or idx > total then
    return false, string.format("stop index out of range (1..%d)", total)
  end

  tour.index = idx
  state.showing_summary = false
  local stop = tour.stops[idx]

  local abs_path = resolve_path(stop.file)
  if not abs_path then
    return false, "invalid stop file path"
  end
  if vim.fn.filereadable(abs_path) == 0 and vim.fn.bufnr(abs_path) == -1 then
    return false, "file not found: " .. stop.file
  end

  local bufnr = vim.fn.bufadd(abs_path)
  vim.fn.bufload(bufnr)
  vim.bo[bufnr].buflisted = true

  local util = require("agent-nvim.util")
  local win = util.show_buffer_in_code_window(bufnr, stop.start_line, 0, { focus = true })
  state.code_win = win
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_call, win, function()
      vim.cmd("normal! zz")
    end)
  end

  render_stop_annotations(bufnr, stop)
  render_card()
  return true
end

local function offer_review_followup()
  if not state.active or not state.active.review_id then
    return
  end
  local review_id = state.active.review_id
  vim.schedule(function()
    local ok, review_flow = pcall(require, "agent-nvim.review_flow")
    if ok and review_flow.on_tour_complete then
      review_flow.on_tour_complete(review_id)
    end
  end)
end

--- Advance to the next stop (or summary card at the end of the tour).
function M.next()
  if not state.active then
    vim.notify("AgentTour: no active tour", vim.log.levels.WARN)
    return false
  end
  local tour = state.active
  if state.showing_summary then
    vim.notify("AgentTour: end of tour (:AgentTourClose or q to finish)", vim.log.levels.INFO)
    return false
  end
  if tour.index < #tour.stops then
    return M.goto_stop(tour.index + 1)
  end
  if tour.summary and tour.summary ~= "" then
    state.showing_summary = true
    state.card_visible = true
    render_card()
    offer_review_followup()
    return true
  end
  vim.notify("AgentTour: reached final stop (:AgentTourClose to finish)", vim.log.levels.INFO)
  offer_review_followup()
  return false
end

--- Move back to the previous stop.
function M.prev()
  if not state.active then
    vim.notify("AgentTour: no active tour", vim.log.levels.WARN)
    return false
  end
  local tour = state.active
  if state.showing_summary then
    state.showing_summary = false
    render_card()
    return true
  end
  if tour.index > 1 then
    return M.goto_stop(tour.index - 1)
  end
  vim.notify("AgentTour: already at first stop", vim.log.levels.INFO)
  return false
end

--- Pick and jump to any stop via `vim.ui.select`.
function M.list()
  if not state.active then
    vim.notify("AgentTour: no active tour", vim.log.levels.WARN)
    return
  end
  local tour = state.active
  local choices = {}
  for i, stop in ipairs(tour.stops) do
    local marker = (i == tour.index and not state.showing_summary) and "* " or "  "
    table.insert(choices, {
      idx = i,
      label = string.format("%s%d. %s  (%s:%d)", marker, i, stop.title, stop.file, stop.start_line),
    })
  end
  vim.ui.select(choices, {
    prompt = "Tour: " .. tour.title,
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if choice then
      M.goto_stop(choice.idx)
    end
  end)
end

--- Toggle visibility of the floating narration card without closing the tour.
function M.toggle_card()
  if not state.active then
    vim.notify("AgentTour: no active tour", vim.log.levels.WARN)
    return
  end
  state.card_visible = not state.card_visible
  render_card()
end

--- Focus the floating narration card (for scrolling long explanations or using card keys).
function M.focus_card()
  if not state.active then
    vim.notify("AgentTour: no active tour", vim.log.levels.WARN)
    return
  end
  state.card_visible = true
  render_card()
  if state.card_win and vim.api.nvim_win_is_valid(state.card_win) then
    vim.api.nvim_set_current_win(state.card_win)
  end
end

--- Ask the active ACP chat a question grounded in the current tour stop.
function M.ask(question)
  if not state.active then
    vim.notify("AgentTour: no active tour", vim.log.levels.WARN)
    return
  end
  local tour = state.active
  local stop = tour.stops[tour.index]
  local function dispatch(q)
    if not q or vim.trim(q) == "" then
      return
    end
    local range = stop.end_line > stop.start_line
        and string.format("%s:%d-%d", stop.file, stop.start_line, stop.end_line)
      or string.format("%s:%d", stop.file, stop.start_line)
    local msg = string.format(
      "[Tour '%s' — Stop %d/%d: %s (%s)]\n%s",
      tour.title,
      tour.index,
      #tour.stops,
      stop.title,
      range,
      vim.trim(q)
    )
    if tour.review_id then
      local ok, review_flow = pcall(require, "agent-nvim.review_flow")
      if ok and review_flow.ask_about_review(tour.review_id, msg) then
        return
      end
    end
    local chat = require("agent-nvim.chat")
    chat.open()
    chat.send(msg)
  end

  if type(question) == "string" and vim.trim(question) ~= "" then
    dispatch(question)
    return
  end
  vim.ui.input({ prompt = string.format("Ask about Stop %d/%d: ", tour.index, #tour.stops) }, dispatch)
end

--- Save the active tour spec as JSON to `path`.
function M.save(path)
  if not state.active then
    return false, "no active tour to save"
  end
  local target = (type(path) == "string" and path ~= "") and path or "agent-tour.json"
  local abs = resolve_path(target)
  local encoded = vim.json.encode({
    title = state.active.title,
    summary = state.active.summary,
    base_ref = state.active.base_ref,
    review_id = state.active.review_id,
    stops = state.active.stops,
  })
  local ok_w, err = pcall(vim.fn.writefile, { encoded }, abs)
  if not ok_w then
    return false, tostring(err)
  end
  vim.notify("AgentTour: saved to " .. target, vim.log.levels.INFO)
  return true, abs
end

--- Load and start a saved JSON tour from `path`.
function M.load(path)
  if type(path) ~= "string" or path == "" then
    return nil, "path required"
  end
  local abs = resolve_path(path)
  if vim.fn.filereadable(abs) == 0 then
    return nil, "tour file not found: " .. path
  end
  local raw = table.concat(vim.fn.readfile(abs), "\n")
  local ok, spec = pcall(vim.json.decode, raw)
  if not ok or type(spec) ~= "table" then
    return nil, "invalid tour JSON: " .. tostring(spec)
  end
  return M.start(spec)
end

--- Return current tour state (or nil when no tour is active).
function M.status()
  if not state.active then
    return nil
  end
  local tour = state.active
  local stop = tour.stops[tour.index]
  return {
    active = true,
    title = tour.title,
    index = tour.index,
    total = #tour.stops,
    showing_summary = state.showing_summary,
    review_id = tour.review_id,
    summary = tour.summary,
    stops = tour.stops,
    stop = stop and {
      title = stop.title,
      file = stop.file,
      start_line = stop.start_line,
      end_line = stop.end_line,
    } or nil,
  }
end

--- Tear down the active tour, restoring keymaps and clearing all highlights/windows.
function M.close()
  clear_annotations()
  destroy_card()
  restore_keymaps()
  if state.saved_qf then
    local prev = state.saved_qf
    state.saved_qf = nil
    pcall(vim.fn.setqflist, {}, "r", {
      title = prev.title or "",
      items = prev.items or {},
    })
  end
  if state.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, state.augroup)
    state.augroup = nil
  end
  state.active = nil
  state.code_win = nil
  state.showing_summary = false
  state.card_visible = true
end

return M
