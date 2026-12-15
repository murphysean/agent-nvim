--- Orchestrates branch reviews, optional tours, and follow-up chats.
---
--- Flow:
---   resolve exact Git scope -> ACP review turn -> Markdown buffer ->
---   optional tour follow-up -> optional chat follow-up.

local M = {}

local function cfg()
  local ok, plugin = pcall(require, "agent-nvim")
  local config = ok and plugin.config or {}
  return config.code_review or {}
end

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO)
end

function M.review_prompt(scope)
  return table.concat({
    "# Branch Code Review",
    "",
    "You are reviewing a Git branch in a live Neovim editor.",
    "Research the change with the available Git, file, search, LSP, and diagnostics tools.",
    "",
    require("agent-nvim.review_scope").prompt_context(scope),
    "",
    "## Review Requirements",
    "- Review only the committed changes in the resolved scope.",
    "- Do not include working-tree-only edits or changes that exist only on the base branch.",
    "- Read surrounding code, callers, tests, and diagnostics where useful.",
    "- Identify concrete correctness, regression, security, performance, and testing issues.",
    "- Reference findings as `path:line` with a severity and an actionable explanation.",
    "- Do not invent issues; say so when the change looks sound.",
    "",
    "## Output",
    "Your FINAL assistant message must be the complete review in Markdown and nothing else.",
    "Include:",
    "1. A title and short summary of the change.",
    "2. Findings ordered by severity, each with `path:line`, impact, and suggested fix.",
    "3. Testing assessment.",
    "4. A verdict: APPROVE, REQUEST_CHANGES, or DISCUSS.",
    "",
    "Do NOT call `tour_start` during this turn. The user will be offered a tour after the review.",
  }, "\n")
end

function M.tour_prompt(record)
  local scope = record.scope
  return table.concat({
    "# Interactive Tour of Completed Review",
    "",
    string.format("The user wants an interactive tour of review `%s`.", record.id),
    "Use the review you just completed in this conversation; do not repeat the research or the full review.",
    "",
    require("agent-nvim.review_scope").prompt_context(scope),
    "",
    "Call `tour_start` exactly once with:",
    string.format("- `review_id`: `%s`", record.id),
    "- `title`: a short descriptive review title",
    string.format("- `base_ref`: `%s`", scope.base_ref),
    "- `stops`: logical findings/changes at the relevant source files and line ranges",
    "- `summary`: the overall verdict, testing notes, and key concerns",
    "",
    "Use annotations (`warn`, `note`, `question`) for issues and callouts.",
    "Stops must point at source files, not the review Markdown buffer.",
    "After the tool call, reply with one short sentence.",
  }, "\n")
end

local function open_review_chat_menu(record)
  local items = {}
  local tour_mode = cfg().tour or "ask"
  if tour_mode ~= "never" then
    table.insert(items, { id = "tour", label = "Start interactive tour" })
  end
  if cfg().offer_chat ~= false then
    table.insert(items, { id = "chat", label = "Open follow-up chat" })
  end
  table.insert(items, { id = "dismiss", label = "Not now" })

  if #items == 1 then
    return
  end

  vim.ui.select(items, {
    prompt = "Review ready",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if not choice or choice.id == "dismiss" then
      return
    end
    if choice.id == "tour" then
      M.start_tour(record)
    elseif choice.id == "chat" then
      M.open_followup_chat(record)
    end
  end)
end

local function on_review_done(record, err, stop_reason, final_text, tour_override)
  if err then
    notify("Review failed: " .. tostring(err.message or err), vim.log.levels.ERROR)
    return
  end
  if stop_reason ~= "end_turn" then
    if stop_reason ~= "cancelled" then
      notify("Review did not complete (" .. tostring(stop_reason) .. ")", vim.log.levels.WARN)
    end
    return
  end
  if not final_text or vim.trim(final_text) == "" then
    notify("Review produced no Markdown output", vim.log.levels.WARN)
    return
  end

  record.review_markdown = final_text
  local review_document = require("agent-nvim.review_document")
  local buf, open_err = review_document.open(record, final_text)
  if not buf then
    notify("Could not open review buffer: " .. tostring(open_err), vim.log.levels.ERROR)
    return
  end

  local tour_mode = tour_override or cfg().tour or "ask"
  if tour_mode == "always" then
    M.start_tour(record)
  else
    open_review_chat_menu(record)
  end
end

--- Start a review of the current branch against `base`.
--- opts: { base?: string, head?: string, cwd?: string, spawn?: table }
function M.start(opts)
  opts = opts or {}
  local scope, err = require("agent-nvim.review_scope").resolve_branch({
    base = opts.base,
    head = opts.head,
    cwd = opts.cwd,
  })
  if not scope then
    notify("Review: " .. tostring(err), vim.log.levels.ERROR)
    return nil, err
  end
  if scope.empty then
    notify(
      string.format("Review: no committed changes from %s to %s", scope.base_ref, scope.head_name or scope.head_ref),
      vim.log.levels.INFO
    )
    return nil, "empty"
  end

  local review_sessions = require("agent-nvim.review_sessions")
  local record = review_sessions.create(scope, {
    title = string.format("Review: %s → %s", scope.head_name or scope.head_ref, scope.base_ref),
  })

  local chat = require("agent-nvim.chat")
  local review_chat = chat.new({
    show = false,
    cwd = scope.repo_root,
    spawn = opts.spawn,
  })
  record.chat_id = review_chat.id

  notify(
    string.format(
      "Reviewing %s against %s (merge-base %s, %d commits, %d files)",
      scope.head_name or scope.head_ref,
      scope.base_ref,
      scope.merge_base:sub(1, 8),
      scope.commit_count or 0,
      #scope.files
    )
  )
  if scope.worktree_dirty then
    notify("Review: working-tree edits are excluded from this branch review", vim.log.levels.INFO)
  end

  chat.send(M.review_prompt(scope), {
    chat = review_chat,
    on_done = function(done_err, stop_reason, final_text)
      on_review_done(record, done_err, stop_reason, final_text, opts.tour)
    end,
  })
  return record
end

--- Ask the originating chat to turn the completed review into a tour.
function M.start_tour(record)
  if not record then
    return false
  end
  if record.tour_started then
    notify("Review tour has already been requested", vim.log.levels.INFO)
    return false
  end
  local chat_sessions = require("agent-nvim.chat.sessions")
  local chat = record.chat_id and chat_sessions.get(record.chat_id)
  if not chat then
    notify("Review chat is no longer available", vim.log.levels.WARN)
    return false
  end
  record.tour_requested = true
  require("agent-nvim.chat").send(M.tour_prompt(record), { chat = chat })
  notify("Building an interactive tour from the review…")
  return true
end

--- Open/focus a chat for follow-up questions about `record`.
--- opts: { question?: string }
function M.open_followup_chat(record, opts)
  opts = opts or {}
  if not record then
    notify("No review context available", vim.log.levels.WARN)
    return nil
  end

  local chat_mod = require("agent-nvim.chat")
  local chat_sessions = require("agent-nvim.chat.sessions")
  local existing = record.chat_id and chat_sessions.get(record.chat_id)
  if existing and existing.session and existing.session:state() ~= "exited" and existing.session:state() ~= "error" then
    chat_mod.focus(existing)
    if opts.question and opts.question ~= "" then
      chat_mod.send(opts.question, { chat = existing })
    end
    return existing
  end

  local review_sessions = require("agent-nvim.review_sessions")
  local followup = chat_mod.new({
    show = false,
    cwd = record.scope and record.scope.repo_root or nil,
    system_prompt = review_sessions.followup_system_prompt(record),
  })
  record.chat_id = followup.id
  chat_mod.focus(followup)
  if opts.question and opts.question ~= "" then
    chat_mod.send(opts.question, { chat = followup })
  end
  return followup
end

--- Resolve a review from the current buffer, active tour, or latest review.
function M.context_record()
  local review_sessions = require("agent-nvim.review_sessions")
  local record = review_sessions.for_buffer(vim.api.nvim_get_current_buf())
  if record then
    return record
  end
  local ok, tour = pcall(require, "agent-nvim.tour")
  local status = ok and tour.status and tour.status() or nil
  if status and status.review_id then
    record = review_sessions.get(status.review_id)
    if record then
      return record
    end
  end
  return review_sessions.latest()
end

function M.open_context_chat()
  return M.open_followup_chat(M.context_record())
end

--- Called by the tour when its closing summary is first shown.
function M.on_tour_complete(review_id)
  if cfg().offer_chat == false then
    return
  end
  local review_sessions = require("agent-nvim.review_sessions")
  local record = review_sessions.get(review_id)
  if not record or record.tour_chat_offered then
    return
  end
  record.tour_chat_offered = true
  vim.ui.select({ "Open follow-up chat", "Not now" }, {
    prompt = "Tour complete. Open a follow-up chat about this review?",
  }, function(choice)
    if choice == "Open follow-up chat" then
      M.open_followup_chat(record)
    end
  end)
end

--- Called by the tour's ask action when the tour belongs to a review.
function M.ask_about_review(review_id, question)
  local review_sessions = require("agent-nvim.review_sessions")
  local record = review_sessions.get(review_id)
  if not record then
    return false
  end
  M.open_followup_chat(record, { question = question })
  return true
end

return M
