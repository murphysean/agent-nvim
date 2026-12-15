--- Chat orchestration: spawn an ACP session, render its events into a
--- chat buffer, manage prompt queueing and mid-turn steering.

local sessions = require("agent-nvim.chat.sessions")
local ui = require("agent-nvim.chat.ui")
local input = require("agent-nvim.chat.input")
local nav = require("agent-nvim.chat.nav")
local permission = require("agent-nvim.chat.permission")
local AcpSession = require("agent-nvim.acp.session")
local live_context = require("agent-nvim.acp.live_context")

local M = {}

local chrome_augroup_ready = false
local function ensure_chrome_autocmd()
  if chrome_augroup_ready then
    return
  end
  chrome_augroup_ready = true
  local grp = vim.api.nvim_create_augroup("agent_nvim_chat_chrome", { clear = true })
  vim.api.nvim_create_autocmd({ "BufWinEnter", "BufEnter" }, {
    group = grp,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      ui.sync_window_chrome(win)
    end,
  })
end

--- Default agent spawn config. Overridable via setup({ acp = { ... } }).
local function default_spawn()
  local cfg = require("agent-nvim").config or {}
  local acp_cfg = cfg.acp or {}
  return {
    command = acp_cfg.command or "goose",
    -- Builtins off: the agent gets ONLY the nvim tools via the MCP bridge.
    -- Enforced even if the user overrides acp.args without the flag.
    args = require("agent-nvim.acp.args").for_command(acp_cfg.command or "goose", acp_cfg.args),
    env = acp_cfg.env or {},
  }
end

local function notify_composer_state(chat)
  local ok, input = pcall(require, "agent-nvim.chat.input")
  if ok and input and input.on_chat_state then
    pcall(input.on_chat_state, chat)
  end
end

local drain_queue

local function sync_live_context(chat, cb)
  if not chat or not chat.session or not chat.session:_supports_goose_system_prompt() then
    cb()
    return
  end

  local enabled = chat.live_context_enabled
  if enabled == nil then
    enabled = live_context.cfg().enabled ~= false
  end

  if not enabled then
    if chat._last_live_context and chat._last_live_context ~= "" then
      chat._last_live_context = ""
      chat.session:set_system_prompt({ mode = "append", key = live_context.KEY, text = "" }, function()
        cb()
      end)
      return
    end
    cb()
    return
  end

  local ok, snapshot = pcall(live_context.build)
  if not ok or type(snapshot) ~= "string" or snapshot == chat._last_live_context then
    cb()
    return
  end

  chat._last_live_context = snapshot
  chat.session:set_system_prompt({ mode = "append", key = live_context.KEY, text = snapshot }, function()
    cb()
  end)
end

local function capture_agent_chunk(chat, text, message_id)
  local capture = chat.turn_capture
  if not capture or text == "" then
    return
  end
  local key = (type(message_id) == "string" and message_id ~= "") and message_id or "__default__"
  if not capture.messages[key] then
    capture.messages[key] = ""
    table.insert(capture.order, key)
  end
  capture.messages[key] = capture.messages[key] .. text
end

local function final_turn_text(chat)
  local capture = chat.turn_capture
  if not capture then
    return ""
  end
  for i = #capture.order, 1, -1 do
    local text = capture.messages[capture.order[i]]
    if text and vim.trim(text) ~= "" then
      return text
    end
  end
  return ""
end

local function start_turn(chat, item)
  if not chat or not chat.session then
    return
  end
  local text = item.text
  chat.manual_cancel = false
  chat.steering_cancel = false
  chat.queue_paused = false
  chat.needs_sep = true
  chat.turn_capture = { messages = {}, order = {} }

  ui.render_queue(chat)
  ui.append_user_prompt(chat, text, { mode = item.mode })
  notify_composer_state(chat)

  local function dispatch()
    if not chat.session or not chat.session:is_ready() then
      return
    end
    chat.session:prompt({ { type = "text", text = text } }, function(err, stop_reason)
      vim.schedule(function()
        local was_manual_cancel = chat.manual_cancel
        local was_steering = chat.steering_cancel
        chat.manual_cancel = false
        chat.steering_cancel = false

        if err then
          ui.append_status(chat, "turn error: " .. (err.message or vim.inspect(err)))
        elseif was_steering and stop_reason == "cancelled" then
          ui.append_status(chat, "[turn interrupted for steering]")
        else
          ui.append_status(chat, "[turn end: " .. tostring(stop_reason) .. "]")
        end

        ui.end_turn(chat)
        chat.needs_sep = true

        if type(item.on_done) == "function" then
          local final_text = final_turn_text(chat)
          local cb_ok, cb_err = pcall(item.on_done, err, stop_reason, final_text, chat)
          if not cb_ok then
            ui.append_status(chat, "turn completion callback error: " .. tostring(cb_err))
          end
        end

        if was_manual_cancel and #(chat.pending_queue or {}) > 0 then
          chat.queue_paused = true
          ui.append_status(
            chat,
            string.format(
              "[%d queued prompt(s) paused after cancel — send a prompt or /resume to continue, /clear-queue to drop]",
              #chat.pending_queue
            )
          )
          ui.render_queue(chat)
          notify_composer_state(chat)
          return
        end

        drain_queue(chat)
      end)
    end)
  end

  sync_live_context(chat, dispatch)
end

drain_queue = function(chat)
  if not chat or not chat.session then
    return
  end
  if chat.queue_paused then
    ui.render_queue(chat)
    notify_composer_state(chat)
    return
  end
  if not chat.session:is_ready() or chat.session:is_busy() then
    ui.render_queue(chat)
    notify_composer_state(chat)
    return
  end
  local queue = chat.pending_queue or {}
  if #queue == 0 then
    ui.render_queue(chat)
    notify_composer_state(chat)
    return
  end

  local next_item = table.remove(queue, 1)
  start_turn(chat, next_item)
end

local function on_status(chat, state, info)
  vim.schedule(function()
    if state == "connecting" then
      ui.append_status(chat, "spawning agent...")
    elseif state == "initialized" then
      ui.append_status(chat, "agent initialized, creating session...")
    elseif state == "ready" then
      ui.append_status(chat, "session ready (id=" .. tostring(info and info.sessionId or "?") .. ")")
      if not chat.background then
        ui.focus_prompt()
      end
      drain_queue(chat)
    elseif state == "error" then
      ui.append_status(chat, "error: " .. vim.inspect(info))
    elseif state == "exited" then
      ui.append_status(chat, "agent exited (code=" .. tostring(info and info.code) .. ")")
    elseif state == "warning" then
      ui.append_status(chat, "warning: " .. tostring(info))
    end
    notify_composer_state(chat)
  end)
end

local function on_update(chat, params)
  local update = params and params.update or {}
  if update.sessionUpdate == "agent_message_chunk" then
    local text = update.content and update.content.text or ""
    capture_agent_chunk(chat, text, update.messageId)
  end

  vim.schedule(function()
    -- Temporarily hide the bottom queue preview while appending streamed text
    -- so new chunks always appear above the pending-queue footer.
    local had_queue = chat.pending_queue and #chat.pending_queue > 0
    if had_queue then
      local saved = chat.pending_queue
      chat.pending_queue = {}
      ui.render_queue(chat)
      chat.pending_queue = saved
    end

    local update = params and params.update or {}
    local kind = update.sessionUpdate
    if kind == "agent_thought_chunk" then
      if ui.opts(chat).show_thinking then
        local text = update.content and update.content.text or ""
        ui.stream_text(chat, kind, text, update.messageId)
      end
    elseif kind == "agent_message_chunk" then
      local text = update.content and update.content.text or ""
      ui.stream_text(chat, kind, text, update.messageId)
    elseif kind == "user_message_chunk" then
      -- Echo from agent (e.g., on session/load replay) — already rendered.
    elseif kind == "tool_call" or kind == "tool_call_update" then
      ui.render_tool_call(chat, update)
    elseif kind == "plan" then
      ui.render_plan(chat, update.entries or {})
    elseif kind == "current_mode_update" then
      ui.append_status(chat, "mode: " .. tostring(update.currentModeId))
    end

    if had_queue then
      ui.render_queue(chat)
    end
  end)
end

local function on_permission(chat, params, respond)
  vim.schedule(function()
    ui.append_status(chat, "permission requested for tool " .. tostring(params.toolCall and params.toolCall.toolCallId))
  end)
  permission.enqueue(chat, params, respond)
end

--- Create a fresh chat (its own buffer + ACP session) and make it active.
--- opts.spawn — optional custom spawn table (used by tests or custom agents).
function M.new(opts)
  opts = opts or {}
  ensure_chrome_autocmd()
  local plugin = require("agent-nvim")
  local chat_id = sessions.new_id()
  local buf = ui.create_buffer(chat_id)
  local chat = {
    id = chat_id,
    buf = buf,
    session = nil,
    tool_lines = {},
    blocks = {},
    pending_queue = {},
    steering_cancel = false,
    manual_cancel = false,
    queue_paused = false,
    background = opts.show == false,
  }
  sessions.add(chat)
  if not chat.background then
    sessions.set_active(chat_id)
  end

  -- Transcript navigation & workspace keymaps (buffer is modifiable=false, selectable).
  vim.keymap.set("n", "<CR>", function()
    nav.goto_under_cursor({ fallback_symbol = true })
  end, { buffer = buf, desc = "acp-chat: goto file or symbol under cursor" })

  vim.keymap.set("n", "gf", function()
    nav.goto_under_cursor({ fallback_symbol = false })
  end, { buffer = buf, desc = "acp-chat: goto file under cursor" })

  vim.keymap.set("n", "gF", function()
    nav.goto_under_cursor({ fallback_symbol = false })
  end, { buffer = buf, desc = "acp-chat: goto file:line under cursor" })

  vim.keymap.set("n", "gd", function()
    nav.goto_symbol_under_cursor()
  end, { buffer = buf, desc = "acp-chat: goto function/symbol definition" })

  vim.keymap.set("n", "za", function()
    ui.toggle_fold(chat)
  end, { buffer = buf, desc = "acp-chat: cycle tool or message fold" })

  vim.keymap.set("n", "zo", function()
    ui.toggle_fold(chat, nil, "open")
  end, { buffer = buf, desc = "acp-chat: expand tool or message fold" })

  vim.keymap.set("n", "zc", function()
    ui.toggle_fold(chat, nil, "close")
  end, { buffer = buf, desc = "acp-chat: collapse tool or message fold" })

  vim.keymap.set("n", "zR", function()
    ui.set_all_folds(chat, true)
  end, { buffer = buf, desc = "acp-chat: expand all tool and message folds" })

  vim.keymap.set("n", "zM", function()
    ui.set_all_folds(chat, false)
  end, { buffer = buf, desc = "acp-chat: collapse all tool and message folds" })

  vim.keymap.set("n", "i", function()
    input.focus()
  end, { buffer = buf, desc = "acp-chat: focus terminal prompt composer" })

  vim.keymap.set("n", "a", function()
    input.focus()
  end, { buffer = buf, desc = "acp-chat: focus terminal prompt composer" })

  vim.keymap.set("n", "]b", function()
    ui.jump_next_block(chat)
  end, { buffer = buf, desc = "acp-chat: next block" })

  vim.keymap.set("n", "[b", function()
    ui.jump_prev_block(chat)
  end, { buffer = buf, desc = "acp-chat: previous block" })

  vim.keymap.set("n", "q", function()
    ui.hide()
  end, { buffer = buf, desc = "acp-chat: hide chat windows" })

  vim.keymap.set("n", "<C-c>", function()
    M.cancel()
  end, { buffer = buf, desc = "acp-chat: cancel turn" })

  -- Activate this chat session whenever the user switches to its buffer tab
  -- (e.g. via NvChad tabufline or `:buffer`), and clean up if wiped/closed.
  vim.api.nvim_create_autocmd("BufEnter", {
    buffer = buf,
    callback = function()
      if sessions.get(chat_id) then
        chat.background = false
        sessions.set_active(chat_id)
        ui.refresh_winbar()
        input.on_chat_state(chat)
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
    buffer = buf,
    once = true,
    callback = function()
      if chat._closing then
        return
      end
      chat._closing = true
      permission.cancel_for_chat(chat_id)
      input.destroy_for_chat(chat)
      if chat.session then
        pcall(function()
          chat.session:stop()
        end)
      end
      sessions.remove(chat_id)
      if not sessions.active() then
        input.hide()
      else
        ui.refresh_winbar()
        input.on_chat_state(sessions.active())
      end
    end,
  })

  local sys_prompt = opts.system_prompt
  if sys_prompt == nil then
    sys_prompt = require("agent-nvim.acp.system_prompt").resolve(plugin.config)
  end

  local sess = AcpSession.new({
    spawn = opts.spawn or default_spawn(),
    cwd = opts.cwd or vim.fn.getcwd(),
    plugin_dir = plugin.plugin_dir(),
    include_bridge = opts.include_bridge ~= false,
    spawn_id = "chat-" .. chat_id,
    client_info = { name = "agent-nvim", version = plugin.version },
    system_prompt = sys_prompt,
    mode = opts.mode or ((plugin.config or {}).acp or {}).mode,
    on_status = function(state, info)
      on_status(chat, state, info)
    end,
    on_update = function(params)
      on_update(chat, params)
    end,
    on_permission = function(params, respond)
      on_permission(chat, params, respond)
    end,
    on_stderr = function(line)
      if line:lower():match("error") or line:lower():match("panic") then
        vim.schedule(function()
          ui.append_status(chat, "[stderr] " .. line)
        end)
      end
    end,
  })
  chat.session = sess

  if opts.show ~= false then
    ui.show()
  end

  sess:start(function(err)
    if err then
      return
    end
    sess:create(function(_)
      -- on_status("ready", ...) triggers drain_queue(chat).
    end)
  end)

  return chat
end

--- Send or queue a prompt text for `chat` (defaults to active chat).
--- opts:
---   chat    (Chat|nil)    target chat (default: active chat)
---   steer   (boolean)     if a turn is in flight, interrupt and steer immediately
---   on_done (function)    called as (err, stop_reason, final_text, chat) when
---                         this turn finishes
function M.send(text, opts)
  opts = opts or {}
  local chat = opts.chat or sessions.active()
  if not chat or not chat.session then
    return false
  end
  text = vim.trim(text or "")
  if text == "" then
    return false
  end
  local on_done = opts.on_done

  chat.pending_queue = chat.pending_queue or {}
  chat.queue_paused = false

  -- Idle and ready: dispatch immediately (unless items are already waiting).
  if chat.session:is_ready() and not chat.session:is_busy() and #chat.pending_queue == 0 then
    start_turn(chat, { text = text, mode = opts.steer and "steer" or "normal", on_done = on_done })
    return true
  end

  if opts.steer then
    -- Insert ahead of normal queued items (behind any earlier steering items).
    local insert_idx = 1
    while insert_idx <= #chat.pending_queue and chat.pending_queue[insert_idx].mode == "steer" do
      insert_idx = insert_idx + 1
    end
    table.insert(chat.pending_queue, insert_idx, { text = text, mode = "steer", on_done = on_done })
    ui.render_queue(chat)
    notify_composer_state(chat)

    if chat.session:is_busy() and not chat.steering_cancel then
      chat.steering_cancel = true
      chat.manual_cancel = false
      permission.cancel_for_chat(chat.id)
      chat.session:cancel()
    elseif chat.session:is_ready() and not chat.session:is_busy() then
      drain_queue(chat)
    end
    return true
  end

  -- Queue mode (while streaming or while still initializing).
  table.insert(chat.pending_queue, { text = text, mode = "queue", on_done = on_done })
  ui.render_queue(chat)
  notify_composer_state(chat)
  if chat.session:is_ready() and not chat.session:is_busy() then
    drain_queue(chat)
  end
  return true
end

--- Interrupt any in-flight turn and immediately steer the agent with `text`.
function M.steer(text, chat)
  return M.send(text, { chat = chat, steer = true })
end

--- Resume a paused prompt queue (after a manual cancel).
function M.resume_queue(chat)
  chat = chat or sessions.active()
  if not chat then
    return
  end
  chat.queue_paused = false
  drain_queue(chat)
end

--- Pop the most recently queued prompt. Returns its text or nil.
function M.pop_queue(chat)
  chat = chat or sessions.active()
  if not chat or not chat.pending_queue or #chat.pending_queue == 0 then
    return nil
  end
  local item = table.remove(chat.pending_queue)
  ui.render_queue(chat)
  notify_composer_state(chat)
  return item and item.text or nil
end

--- Clear all pending queued prompts for `chat`. Returns number removed.
function M.clear_queue(chat)
  chat = chat or sessions.active()
  if not chat or not chat.pending_queue then
    return 0
  end
  local count = #chat.pending_queue
  chat.pending_queue = {}
  chat.queue_paused = false
  ui.render_queue(chat)
  notify_composer_state(chat)
  return count
end

--- Submit whatever is on the legacy prompt line of the active chat.
--- Routes through M.send() so submitting while busy queues instead of dropping!
function M.submit(opts)
  local chat = sessions.active()
  if not chat or not chat.session then
    return
  end
  local text = ui.consume_prompt(chat)
  if not text or text == "" then
    return
  end
  vim.cmd("stopinsert")
  M.send(text, { chat = chat, steer = opts and opts.steer == true })
end

--- Open the chat window. If no chats exist yet, create the first one.
function M.open()
  local chat = sessions.active()
  if not chat then
    chat = M.new()
  else
    chat.background = false
    ui.show()
    ui.focus_prompt()
  end
  return chat
end

--- Focus a specific chat (or the active one), creating no new session.
function M.focus(chat)
  chat = chat or sessions.active()
  if not chat then
    return nil
  end
  chat.background = false
  sessions.set_active(chat.id)
  ui.show()
  ui.refresh_winbar()
  input.on_chat_state(chat)
  ui.focus_prompt()
  return chat
end

--- Toggle the chat workspace (hide composer + restore code buffer if open,
--- otherwise show transcript buffer + bottom terminal composer).
function M.toggle()
  if input.is_visible() then
    ui.hide()
  else
    M.open()
  end
end

function M.next()
  sessions.next()
  local chat = sessions.active()
  if chat then
    chat.background = false
  end
  ui.show()
  ui.refresh_winbar()
  input.on_chat_state(sessions.active())
end

function M.prev()
  sessions.prev()
  local chat = sessions.active()
  if chat then
    chat.background = false
  end
  ui.show()
  ui.refresh_winbar()
  input.on_chat_state(sessions.active())
end

function M.switch(chat_id)
  local chat = sessions.get(chat_id)
  if not chat then
    vim.notify("acp-chat: no session " .. tostring(chat_id), vim.log.levels.WARN)
    return
  end
  chat.background = false
  sessions.set_active(chat_id)
  ui.show()
  ui.refresh_winbar()
  input.on_chat_state(sessions.active())
end

function M.list()
  local out = {}
  for _, c in ipairs(sessions.list()) do
    local busy = (c.session and c.session:is_busy()) and " (streaming)" or ""
    local q = (c.pending_queue and #c.pending_queue > 0) and string.format(" queued=%d", #c.pending_queue) or ""
    table.insert(out, string.format("[%s] state=%s%s%s", c.id, c.session and c.session:state() or "?", busy, q))
  end
  return table.concat(out, "\n")
end

--- Cancel the in-flight turn of the active chat (pausing any queued prompts).
function M.cancel()
  local chat = sessions.active()
  if chat and chat.session then
    if chat.session:is_busy() then
      chat.manual_cancel = true
      chat.steering_cancel = false
      permission.cancel_for_chat(chat.id)
      chat.session:cancel()
    end
  end
end

--- Close the active chat, terminating its session.
function M.close()
  local chat = sessions.active()
  if not chat then
    return
  end
  chat._closing = true
  permission.cancel_for_chat(chat.id)
  input.destroy_for_chat(chat)
  if chat.session then
    pcall(function()
      chat.session:stop()
    end)
  end
  sessions.remove(chat.id)
  if sessions.active() then
    ui.show()
    ui.refresh_winbar()
  else
    ui.hide()
  end
  if vim.api.nvim_buf_is_valid(chat.buf) then
    pcall(vim.api.nvim_buf_delete, chat.buf, { force = true })
  end
end

function M.shutdown()
  permission.cancel_all()
  local ok_in, input = pcall(require, "agent-nvim.chat.input")
  if ok_in and input and input.shutdown_all then
    pcall(input.shutdown_all)
  end
  sessions.shutdown_all({ sync = true })
  require("agent-nvim.acp.pool").shutdown_all({ sync = true })
end

return M
