local registry = require("agent-nvim.mcp.registry")
local util = require("agent-nvim.util")
local format = require("agent-nvim.tools.format")

local closed_terminals = {}
local closed_order = {}
local MAX_CLOSED_CACHE = 32

local function snapshot_closed_terminal(bufnr, exit_code)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if vim.bo[bufnr].buftype ~= "terminal" and not vim.b[bufnr].agent_nvim_tool_term then
    return
  end
  local ok_lines, lines = pcall(vim.api.nvim_buf_get_lines, bufnr, 0, -1, false)
  local prev = closed_terminals[bufnr]
  local code = type(exit_code) == "number" and exit_code
    or vim.b[bufnr].agent_nvim_term_exit_code
    or (prev and prev.exit_code)
  if not prev then
    table.insert(closed_order, bufnr)
    if #closed_order > MAX_CLOSED_CACHE then
      local oldest = table.remove(closed_order, 1)
      closed_terminals[oldest] = nil
    end
  end
  closed_terminals[bufnr] = {
    exit_code = code,
    lines = (ok_lines and type(lines) == "table") and lines or (prev and prev.lines) or {},
  }
end

local term_status_group = vim.api.nvim_create_augroup("agent_nvim_term_status", { clear = true })
vim.api.nvim_create_autocmd("TermClose", {
  group = term_status_group,
  callback = function(ev)
    if ev.buf and vim.api.nvim_buf_is_valid(ev.buf) then
      local status = vim.v.event and vim.v.event.status
      vim.b[ev.buf].agent_nvim_term_exited = true
      if type(status) == "number" then
        vim.b[ev.buf].agent_nvim_term_exit_code = status
      end
      snapshot_closed_terminal(ev.buf, status)
    end
  end,
})
vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
  group = term_status_group,
  callback = function(ev)
    if ev.buf and vim.api.nvim_buf_is_valid(ev.buf) then
      snapshot_closed_terminal(ev.buf, nil)
    end
  end,
})

local function terminal_exit_status(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return true, nil
  end
  if vim.b[bufnr].agent_nvim_term_exited then
    return true, vim.b[bufnr].agent_nvim_term_exit_code
  end
  local chan = vim.bo[bufnr].channel
  if not chan or chan == 0 then
    return true, nil
  end
  local ok, res = pcall(vim.fn.jobwait, { chan }, 0)
  if ok and type(res) == "table" and res[1] ~= nil then
    if res[1] == -1 then
      return false, nil
    elseif res[1] == -3 then
      return true, vim.b[bufnr].agent_nvim_term_exit_code
    else
      vim.b[bufnr].agent_nvim_term_exited = true
      vim.b[bufnr].agent_nvim_term_exit_code = res[1]
      return true, res[1]
    end
  end
  return false, nil
end

local function format_lines_tail(bufnr, all, state_tag, max_lines, verbose)
  local last_nonblank = #all
  while last_nonblank > 0 and all[last_nonblank]:match("^%s*$") do
    last_nonblank = last_nonblank - 1
  end
  if last_nonblank == 0 then
    return string.format("Terminal buf #%d [%s] (empty)", bufnr, state_tag)
  end

  if verbose then
    local slice = vim.list_slice(all, 1, last_nonblank)
    return string.format(
      "Terminal buf #%d [%s] (1-%d of %d):\n%s",
      bufnr,
      state_tag,
      last_nonblank,
      last_nonblank,
      table.concat(slice, "\n")
    )
  end

  local count = math.max(1, max_lines or 50)
  local start_idx = math.max(1, last_nonblank - count + 1)
  local out = {
    string.format(
      "Terminal buf #%d [%s] (lines %d-%d of %d):",
      bufnr,
      state_tag,
      start_idx,
      last_nonblank,
      last_nonblank
    ),
  }
  for i = start_idx, last_nonblank do
    table.insert(out, format.clip_line(all[i], 300, false))
  end
  return table.concat(out, "\n")
end

local function format_terminal_tail(bufnr, max_lines, verbose, status_note)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    local snap = closed_terminals[bufnr]
    if snap then
      local tag = snap.exit_code ~= nil and ("exited " .. tostring(snap.exit_code)) or "exited"
      tag = tag .. ", buffer closed on exit"
      if status_note and status_note ~= "" and status_note ~= "closed" then
        tag = tag .. ", " .. status_note
      end
      return format_lines_tail(bufnr, snap.lines or {}, tag, max_lines, verbose)
    end
    return string.format("Terminal buf #%d [closed] (terminal buffer closed when its process exited)", bufnr)
  end

  local exited, code = terminal_exit_status(bufnr)
  local state_tag = exited and (code ~= nil and ("exited " .. tostring(code)) or "exited") or "running"
  if status_note and status_note ~= "" then
    state_tag = state_tag .. ", " .. status_note
  end

  local all = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  return format_lines_tail(bufnr, all, state_tag, max_lines, verbose)
end

local function has_nvchad_term()
  local ok, term = pcall(require, "nvchad.term")
  if ok then
    return term
  end
  return nil
end

local function nvchad_pos(direction)
  if direction == "vertical" then
    return "vsp"
  elseif direction == "float" then
    return "float"
  else
    return "sp"
  end
end

registry.register("terminal_open", {
  annotations = {
    title = "Open Terminal",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = false,
    openWorldHint = true,
  },
  description = "Open a Neovim terminal buffer in a split, tab, or float",
  inputSchema = {
    type = "object",
    properties = {
      command = {
        type = "string",
        description = "Command to run in the terminal. Default: user's shell.",
      },
      direction = {
        type = "string",
        enum = { "horizontal", "vertical", "tab", "float" },
        description = "Where to open the terminal. Default: horizontal split.",
      },
      size = {
        type = "integer",
        description = "Size (height for horizontal, width for vertical). Default: half.",
      },
      focus = {
        type = "boolean",
        description = "Focus the newly opened terminal window. Default: false when user is in chat/terminal.",
      },
    },
  },
}, function(args)
  local prev_win = vim.api.nvim_get_current_win()
  local keep_focus = (args.focus ~= true) and util.in_interactive_chat_or_term()
  local direction = args.direction or "horizontal"
  local bufnr, chan

  local function open_in_split()
    if direction == "tab" then
      vim.cmd("tabnew")
    elseif direction == "float" then
      local width = math.floor(vim.o.columns * 0.8)
      local height = math.floor(vim.o.lines * 0.8)
      local row = math.floor((vim.o.lines - height) / 2)
      local col = math.floor((vim.o.columns - width) / 2)
      local buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_open_win(buf, true, {
        relative = "editor",
        width = width,
        height = height,
        row = row,
        col = col,
        style = "minimal",
        border = "rounded",
      })
    else
      -- Anchor tool terminals relative to a code window so we never split
      -- inside or clobber the protected chat transcript or bottom composer.
      local anchor_win = util.ensure_code_window(nil, { focus = true })
      local split_cmd = direction == "vertical" and "rightbelow vsplit" or "belowright split"
      vim.api.nvim_win_call(anchor_win, function()
        vim.cmd(split_cmd)
        if args.size then
          vim.cmd((direction == "vertical" and "vertical resize " or "resize ") .. args.size)
        end
      end)
    end

    local cmd = args.command and ("term " .. args.command) or "term"
    vim.cmd(cmd)

    bufnr = vim.api.nvim_get_current_buf()
    chan = vim.bo[bufnr].channel
  end

  local nvterm = has_nvchad_term()
  -- Only delegate to nvchad.term for float/vertical, or when no chat composer
  -- is occupying the bottom horizontal terminal slot.
  local composer_visible = false
  local ok_in, chat_input = pcall(require, "agent-nvim.chat.input")
  if ok_in and chat_input and chat_input.is_visible then
    composer_visible = chat_input.is_visible()
  end

  -- Only delegate to nvchad.term for interactive shells (no explicit command).
  -- When `args.command` is provided, always run `:term <cmd>` directly so
  -- one-shot commands run as real jobs with accurate exit codes in every
  -- direction (horizontal, vertical, tab, and float).
  if nvterm and not args.command and (direction == "float" or (direction == "vertical") or not composer_visible) then
    local opts = {
      id = "mcp_term_" .. nvchad_pos(direction),
      pos = nvchad_pos(direction),
    }
    if args.command then
      opts.cmd = args.command
    end
    -- Ensure nvterm splits relative to a non-protected window.
    local anchor_win = util.ensure_code_window(nil, { focus = true })
    if anchor_win and vim.api.nvim_win_is_valid(anchor_win) then
      vim.api.nvim_set_current_win(anchor_win)
    end
    nvterm.new(opts)
    bufnr = vim.api.nvim_get_current_buf()
    chan = vim.bo[bufnr].channel
  else
    open_in_split()
  end

  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.b[bufnr].agent_nvim_tool_term = true
  end

  if keep_focus and vim.api.nvim_win_is_valid(prev_win) then
    vim.api.nvim_set_current_win(prev_win)
  end

  return string.format("Opened terminal buf #%d (chan %d)", bufnr, chan or 0)
end)

registry.register("terminal_send", {
  annotations = {
    title = "Send to Terminal",
    readOnlyHint = false,
    destructiveHint = true,
    idempotentHint = false,
    openWorldHint = true,
  },
  description = "Send keystrokes or text to a Neovim terminal buffer",
  inputSchema = {
    type = "object",
    properties = {
      buffer = {
        type = "integer",
        description = "Buffer number of the terminal",
      },
      text = {
        type = "string",
        description = "Text to send to the terminal",
      },
      newline = {
        type = "boolean",
        description = "Append a newline (execute the command). Default true.",
      },
    },
    required = { "buffer", "text" },
  },
}, function(args)
  local bufnr = args.buffer
  if not vim.api.nvim_buf_is_valid(bufnr) then
    error("Invalid terminal buffer")
  end

  local chan = vim.bo[bufnr].channel
  if not chan or chan == 0 then
    error("Buffer is not a terminal")
  end

  local text = args.text
  if args.newline ~= false then
    text = text .. "\n"
  end

  vim.api.nvim_chan_send(chan, text)
  return string.format("Sent to terminal buf #%d", bufnr)
end)

registry.register("terminal_read", {
  annotations = {
    title = "Read Terminal Output",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Read recent non-empty scrollback lines and running/exit status from a Neovim terminal buffer (default last 50 lines; pass lines or verbose=true for more).",
  inputSchema = {
    type = "object",
    properties = {
      buffer = {
        type = "integer",
        description = "Buffer number of the terminal",
      },
      lines = {
        type = "integer",
        description = "Number of recent non-trailing-blank lines to read. Default: 50.",
      },
      verbose = {
        type = "boolean",
        description = "Return entire terminal scrollback buffer. Default: false.",
      },
    },
    required = { "buffer" },
  },
}, function(args)
  local bufnr = args.buffer
  if not vim.api.nvim_buf_is_valid(bufnr) then
    if closed_terminals[bufnr] then
      return format_terminal_tail(bufnr, args.lines, args.verbose == true)
    end
    error("Terminal buffer #" .. tostring(bufnr) .. " is no longer open (closed when its process exited)")
  end
  if vim.bo[bufnr].buftype ~= "terminal" then
    error("Buffer #" .. tostring(bufnr) .. " is not a terminal buffer")
  end

  return format_terminal_tail(bufnr, args.lines, args.verbose == true)
end)

registry.register("terminal_wait", {
  annotations = {
    title = "Wait for Terminal",
    readOnlyHint = true,
    openWorldHint = false,
  },
  async = true,
  description = "Wait for a Neovim terminal buffer to exit, match a substring pattern, or become idle (no new output for idle_ms), returning its exit status and recent output without manual sleep/polling.",
  inputSchema = {
    type = "object",
    properties = {
      buffer = {
        type = "integer",
        description = "Buffer number of the terminal",
      },
      pattern = {
        type = "string",
        description = "Optional substring to wait for in the terminal output (resolves as soon as it appears).",
      },
      idle_ms = {
        type = "integer",
        description = "Optional idle quiet period in milliseconds (resolves once output stops changing for this long).",
      },
      timeout = {
        type = "integer",
        description = "Maximum wait time in milliseconds. Default: 30000 (30 seconds).",
      },
      lines = {
        type = "integer",
        description = "Number of recent lines to return once complete. Default: 50.",
      },
    },
    required = { "buffer" },
  },
}, function(args, resolve)
  local bufnr = args.buffer
  if not vim.api.nvim_buf_is_valid(bufnr) then
    if closed_terminals[bufnr] then
      resolve(format_terminal_tail(bufnr, args.lines, false))
      return
    end
    error("Terminal buffer #" .. tostring(bufnr) .. " is no longer open (closed when its process exited)")
  end
  if vim.bo[bufnr].buftype ~= "terminal" then
    error("Buffer #" .. tostring(bufnr) .. " is not a terminal buffer")
  end

  local uv = vim.uv or vim.loop
  local timeout_ms = args.timeout or 30000
  local idle_ms = args.idle_ms
  local pattern = args.pattern
  local start_ms = uv.now()
  local last_change_ms = start_ms
  local last_snapshot = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")

  local timer = uv.new_timer()
  local finished = false

  local function finish(note)
    if finished then
      return
    end
    finished = true
    if timer then
      pcall(timer.stop, timer)
      pcall(timer.close, timer)
      timer = nil
    end
    resolve(format_terminal_tail(bufnr, args.lines, false, note))
  end

  local function poll()
    if finished then
      return
    end
    if not vim.api.nvim_buf_is_valid(bufnr) then
      finish("closed")
      return
    end

    local now = uv.now()
    local cur_snapshot = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
    if cur_snapshot ~= last_snapshot then
      last_snapshot = cur_snapshot
      last_change_ms = now
    end

    if pattern and pattern ~= "" and cur_snapshot:find(pattern, 1, true) then
      finish("matched pattern")
      return
    end

    local exited = terminal_exit_status(bufnr)
    if exited then
      finish(nil)
      return
    end

    if idle_ms and idle_ms > 0 and (now - last_change_ms) >= idle_ms then
      finish(string.format("idle %dms", idle_ms))
      return
    end

    if (now - start_ms) >= timeout_ms then
      finish(string.format("timeout after %dms", timeout_ms))
      return
    end
  end

  poll()
  if not finished and timer then
    timer:start(100, 100, vim.schedule_wrap(poll))
  end
end)
