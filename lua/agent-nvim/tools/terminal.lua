local registry = require("agent-nvim.mcp.registry")
local util = require("agent-nvim.util")
local format = require("agent-nvim.tools.format")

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

  if nvterm and (direction == "float" or (direction == "vertical") or not composer_visible) then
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
  description = "Read recent non-empty scrollback lines from a Neovim terminal buffer (default last 50 lines; pass lines or verbose=true for more).",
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
    error("Invalid terminal buffer")
  end
  if vim.bo[bufnr].buftype ~= "terminal" then
    error("Buffer #" .. tostring(bufnr) .. " is not a terminal buffer")
  end

  local all = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  -- Terminal buffers often end with screen-height blank padding lines; strip them.
  local last_nonblank = #all
  while last_nonblank > 0 and all[last_nonblank]:match("^%s*$") do
    last_nonblank = last_nonblank - 1
  end
  if last_nonblank == 0 then
    return string.format("Terminal buf #%d (empty)", bufnr)
  end

  if args.verbose then
    local slice = vim.list_slice(all, 1, last_nonblank)
    return string.format(
      "Terminal buf #%d (1-%d of %d):\n%s",
      bufnr,
      last_nonblank,
      last_nonblank,
      table.concat(slice, "\n")
    )
  end

  local count = math.max(1, args.lines or 50)
  local start_idx = math.max(1, last_nonblank - count + 1)
  local out = { string.format("Terminal buf #%d (lines %d-%d of %d):", bufnr, start_idx, last_nonblank, last_nonblank) }
  for i = start_idx, last_nonblank do
    table.insert(out, format.clip_line(all[i], 300, false))
  end
  return table.concat(out, "\n")
end)
