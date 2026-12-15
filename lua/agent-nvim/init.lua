local M = {}
M.version = require("agent-nvim.version")

M.config = {
  host = "127.0.0.1",
  -- Default 0: kernel picks a free port, lockfile records it. Each running
  -- nvim gets its own endpoint, so multiple instances don't collide.
  -- Set to a fixed port (e.g. 3000) for legacy single-instance setups.
  port = 0,
  auto_start = true,
  allow_code_execution = true,
  review_edits = true,
  -- When true (alongside review_edits = true), also prompt before creating
  -- brand-new files with write_file. Default false (only existing files diff).
  review_new_files = false,
  log_level = "info",
  -- MCP protocol eras. Legacy revisions (2025-11-25 and older) handshake with
  -- `initialize` and are served per HTTP session. The 2026-07-28 revision is
  -- stateless: every request carries its own `_meta`, `server/discover`
  -- replaces the handshake, and change notifications come from
  -- `subscriptions/listen` streams instead of session subscriptions. Both eras
  -- are served on the same endpoint; set this to false to advertise and serve
  -- only the legacy revisions.
  protocol_2026 = true,
  -- Where the edit review decision is made, for 2026-07-28 clients.
  -- false (default) = always use Neovim's native in-buffer review UI
  --                   ([a]ccept / [A]lways / [r]eject / [R]eason / [e]dit),
  --                   which queues batched edits and works even when an MCP
  --                   client advertises `elicitation` without rendering a prompt.
  -- true            = delegate to the client (MRTR `input_required` +
  --                   `elicitation/create`) when it declares `elicitation`.
  review_via_client = false,
  -- Branch code review (`:AgentReviewBranch`, `<leader>ab`).
  -- default_base: base ref to use when the command has no argument; nil
  --               auto-detects origin/HEAD, main, or master.
  -- tour: "ask" offers a tour after the review, "always" starts one, "never"
  --       leaves only the review buffer.
  -- offer_chat: offer a contextual follow-up chat after review/tour.
  code_review = {
    default_base = nil,
    tour = "ask",
    offer_chat = true,
  },
  -- ACP chat: spawn config for the agent. Set to nil to disable.
  -- The agent runs with `--no-builtins` (enforced on every spawn path, even
  -- if overridden here): it gets ONLY the nvim tools exposed through the
  -- agent-nvim MCP bridge (no developer/editor/shell builtins).
  acp = {
    command = "goose",
    args = { "acp", "--no-builtins" },
    env = {},
    -- Optional ACP session mode selected right after session/new. Kiro CLI
    -- exposes agent profiles (~/.kiro/agents/*.json) as modes, so this is how
    -- a Kiro profile's prompt and tool list get applied, e.g. mode = "nvim".
    mode = nil,
    -- System prompt guidance injected into ACP chat sessions:
    --   mode  = "append" (layer on top of agent's default prompt) | "set" (replace) | "off"
    --   extra = optional string or function() returning additional instructions
    system_prompt = {
      mode = "append",
      extra = nil,
    },
    -- Live Neovim context snapshot (active buffer, cursor, Treesitter scope,
    -- LSP outline, open buffers, diagnostics) injected under its own keyed
    -- system-prompt slot (`key = "nvim-context"`) before each chat turn.
    live_context = {
      enabled = true,
      max_buffers = 15,
      max_diagnostics = 10,
      max_symbols = 25,
      include_lsp = true,
      include_treesitter = true,
    },
  },
  chat_height = 15,
  -- Height (in lines) of the bottom terminal input composer window.
  chat_input_height = 6,
  -- Tool behavior & condensed-output defaults.
  tools = {
    -- List buffers opened automatically when a tool reads/inspects a file that
    -- is not yet in Neovim's buffer list (visible in bufferline / :ls).
    buflisted = true,
    -- When true and no code window exists in the current tab, open agent file
    -- views in a dedicated tabpage instead of splitting beside the chat window.
    dedicated_tab = false,
    -- Default max lines returned by read_file / buffer_get_content when no
    -- explicit end_line is requested.
    read_limit = 100,
    -- Default max entries returned by list_files.
    list_limit = 100,
    -- Default max matches/items returned by search, diagnostics, references,
    -- symbols, quickfix, keymaps, and commands tools.
    search_limit = 50,
    -- Default max output lines returned by run / nvim_exec / nvim_eval / lua_exec.
    exec_max_lines = 80,
    -- Max characters per single match/preview line before clipping.
    max_line_chars = 160,
    -- Default max lines returned by lsp_hover unless verbose = true.
    hover_max_lines = 40,
  },
  -- Chat display options.
  chat = {
    -- Where chat transcripts are shown:
    --   "split" = a window split off the code window, holding a tab for each
    --             chat in its winbar, with the prompt composer at the bottom
    --             of the same column.
    --   "main"  = in the main code window as a regular buffer, with the
    --             composer in the bottom terminal slot (the previous layout).
    layout = "split",
    -- Split placement for layout = "split". position: "right" | "left" |
    -- "below" | "above". size: fraction of the code window (< 1) or a fixed
    -- column/row count (>= 1).
    split = { position = "right", size = 0.4 },
    -- List transcript buffers in `:ls` and NvChad's tabufline, alongside your
    -- code buffers. nil = only for layout = "main"; set true to combine the
    -- chat tabs with the buffer tabs in the split layout too.
    listed = nil,
    -- Toggle the chat from normal or terminal mode (including the composer),
    -- like NvChad's <A-h>/<A-v> terminals. Set false to disable.
    toggle_key = "<A-a>",
    -- Render agent reasoning (agent_thought_chunk) in the chat buffer.
    show_thinking = false,
    -- Apply treesitter markdown highlighting (headings, code, bold, links) to
    -- agent messages.
    markdown = true,
    -- Re-highlight the message as it streams. Text is written raw in either
    -- case and markdown is applied on top via extmarks; disable this to apply
    -- it only once the message is complete (calmer for long answers, at the
    -- cost of showing raw ** and ` markers while it arrives).
    live_markdown = true,
    -- Prefix status/tool/plan lines with emoji icons.
    emoji = false,
    -- Render each tool call as two lines — "Tool Call:" when the call starts
    -- and "Tool Result:" when it finishes — so calls and their outcomes stay
    -- in the order they happened. Set false for the legacy single-line card
    -- that gets rewritten in place.
    tool_output = true,
    -- Wrap each batch of tool calls in a ruled card with ▸ / ◂ direction
    -- arrows and a few preview lines of the result. Set false for plain
    -- "Tool Call:"/"Tool Result:" lines.
    tool_cards = true,
    -- Lines of result body shown inside a card before eliding (used when
    -- fold_tool_output = false).
    tool_preview_lines = 3,
    -- Collapse tool result bodies to a single summary line by default; press
    -- `<Tab>` or `za` on any tool result to expand/collapse its full output
    -- (`zR` / `zM` for all).
    fold_tool_output = true,
    -- Show the ▸ (call) / ◂ (result) direction arrows.
    card_arrows = true,
    -- Rule drawn between turns (and between agent-loop steps within a turn).
    -- Set to "" to disable.
    step_separator = "─",
    -- Rule geometry. Rules are a fixed width and indented rather than sized to
    -- the window, so the transcript stays stable when the window is resized.
    rule_width = 40,
    rule_indent = 2,
    -- Rule character, shared by the turn card and tool cards.
    rule_char = "─",
    -- Gutter bar marking the user's prompt, distinguishing it from the agent's
    -- reply. Set to "" to disable.
    prompt_gutter = "│",
  },
}

function M.setup(opts)
  if M._initialized then
    return
  end
  M._initialized = true

  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  require("agent-nvim.util").setup_tracking()

  vim.api.nvim_create_user_command("McpStart", function()
    M.start()
  end, { desc = "Start the MCP server" })

  vim.api.nvim_create_user_command("McpStop", function()
    M.stop()
  end, { desc = "Stop the MCP server" })

  vim.api.nvim_create_user_command("McpStatus", function()
    local server = require("agent-nvim.server")
    if server.is_running() then
      local sess = require("agent-nvim.sessions")
      vim.notify(
        string.format("MCP v%s server running on %s (%d active sessions)", M.version, server.url(), sess.count()),
        vim.log.levels.INFO
      )
    else
      vim.notify("MCP server is not running", vim.log.levels.WARN)
    end
  end, { desc = "Show MCP server status" })

  vim.api.nvim_create_user_command("McpUrl", function(cmd_opts)
    local server = require("agent-nvim.server")
    local url = server.url()
    if not url then
      vim.notify("MCP server is not running", vim.log.levels.WARN)
      return
    end
    if cmd_opts.bang then
      vim.fn.setreg("+", url)
      vim.notify("MCP URL copied to clipboard: " .. url, vim.log.levels.INFO)
    else
      vim.notify(url, vim.log.levels.INFO)
    end
  end, { desc = "Print the MCP server URL (use :McpUrl! to copy to clipboard)", bang = true })

  vim.api.nvim_create_user_command("McpSample", function(cmd_opts)
    local sampling = require("agent-nvim.mcp.sampling")
    local prompt = cmd_opts.args ~= "" and cmd_opts.args or "Hello from Neovim!"
    sampling.create_message({
      messages = {
        { role = "user", content = { type = "text", text = prompt } },
      },
      maxTokens = 256,
    }, function(result, err)
      vim.schedule(function()
        if err then
          vim.notify("Sampling error: " .. vim.inspect(err), vim.log.levels.ERROR)
        elseif result then
          local text = result.content and result.content.text or vim.inspect(result)
          vim.notify("Sampling response: " .. text, vim.log.levels.INFO)
        end
      end)
    end)
    vim.notify("Sampling request sent (waiting for client response...)", vim.log.levels.INFO)
  end, { desc = "Send a sampling/createMessage request to the MCP client", nargs = "?" })

  vim.api.nvim_create_user_command("McpAutoComplete", function(cmd_opts)
    local hint = cmd_opts.args ~= "" and cmd_opts.args or nil
    local visual = cmd_opts.range > 0
    require("agent-nvim.autocomplete").complete(hint, visual)
  end, { desc = "AI-powered code completion at cursor via sampling", nargs = "?", range = true })

  vim.api.nvim_create_user_command("McpGenSnippets", function(cmd_opts)
    require("agent-nvim.snippets").generate({ filetype = cmd_opts.args ~= "" and cmd_opts.args or nil })
  end, { desc = "Generate project-local LuaSnip snippets for a filetype with the configured agent", nargs = "?" })

  -- ACP chat commands.
  vim.api.nvim_create_user_command("AcpChat", function()
    require("agent-nvim.chat").open()
  end, { desc = "Open the acp-chat window (creates a session if none exist)" })

  vim.api.nvim_create_user_command("AcpChatToggle", function()
    require("agent-nvim.chat").toggle()
  end, { desc = "Toggle the acp-chat window (keeps session alive when hidden)" })

  vim.api.nvim_create_user_command("AcpChatNew", function()
    require("agent-nvim.chat").new()
  end, { desc = "Start a new acp-chat session in a new buffer/process" })

  vim.api.nvim_create_user_command("AcpChatNext", function()
    require("agent-nvim.chat").next()
  end, { desc = "Switch to the next acp-chat session" })

  vim.api.nvim_create_user_command("AcpChatPrev", function()
    require("agent-nvim.chat").prev()
  end, { desc = "Switch to the previous acp-chat session" })

  vim.api.nvim_create_user_command("AcpChatSwitch", function(cmd_opts)
    require("agent-nvim.chat").switch(cmd_opts.args)
  end, { desc = "Switch to a specific acp-chat session by id", nargs = 1 })

  vim.api.nvim_create_user_command("AcpChatList", function()
    vim.notify(require("agent-nvim.chat").list(), vim.log.levels.INFO)
  end, { desc = "List active acp-chat sessions" })

  vim.api.nvim_create_user_command("AcpChatCancel", function()
    require("agent-nvim.chat").cancel()
  end, { desc = "Cancel the in-flight turn of the active acp-chat session" })

  vim.api.nvim_create_user_command("AcpChatSend", function(cmd_opts)
    require("agent-nvim.chat").send(cmd_opts.args)
  end, { desc = "Send or queue a prompt in the active acp-chat session", nargs = "+" })

  vim.api.nvim_create_user_command("AcpChatSteer", function(cmd_opts)
    require("agent-nvim.chat").steer(cmd_opts.args)
  end, { desc = "Interrupt in-flight turn and immediately steer the active acp-chat session", nargs = "+" })

  vim.api.nvim_create_user_command("AcpChatContext", function()
    local ctx = require("agent-nvim.acp.live_context").build()
    vim.notify(ctx, vim.log.levels.INFO)
  end, { desc = "Preview the live Neovim editor context injected into acp-chat turns" })

  vim.api.nvim_create_user_command("AcpChatClose", function()
    require("agent-nvim.chat").close()
  end, { desc = "Close the active acp-chat session and terminate its agent process" })

  vim.api.nvim_create_user_command("McpReviewAccept", function()
    require("agent-nvim.review").accept()
  end, { desc = "Accept the active pending MCP edit review" })

  vim.api.nvim_create_user_command("McpReviewAcceptAll", function()
    require("agent-nvim.review").accept_all()
  end, { desc = "Accept active and queued MCP edit reviews and auto-accept future edits" })

  vim.api.nvim_create_user_command("McpReviewReject", function(cmd_opts)
    require("agent-nvim.review").reject(cmd_opts.args)
  end, { desc = "Reject the active pending MCP edit review (optional reason)", nargs = "?" })

  vim.api.nvim_create_user_command("McpReviewFocus", function()
    require("agent-nvim.review").focus()
  end, { desc = "Jump to the buffer/line of the active pending MCP edit review" })

  vim.api.nvim_create_user_command("AgentTourNext", function()
    require("agent-nvim.tour").next()
  end, { desc = "Advance to the next stop in the active code tour" })

  vim.api.nvim_create_user_command("AgentTourPrev", function()
    require("agent-nvim.tour").prev()
  end, { desc = "Go back to the previous stop in the active code tour" })

  vim.api.nvim_create_user_command("AgentTourGoto", function(cmd_opts)
    local ok, err = require("agent-nvim.tour").goto_stop(tonumber(cmd_opts.args))
    if not ok and err then
      vim.notify("AgentTour: " .. err, vim.log.levels.WARN)
    end
  end, { desc = "Jump to a 1-based stop number in the active code tour", nargs = 1 })

  vim.api.nvim_create_user_command("AgentTourList", function()
    require("agent-nvim.tour").list()
  end, { desc = "Pick and jump to any stop in the active code tour" })

  vim.api.nvim_create_user_command("AgentTourToggle", function()
    require("agent-nvim.tour").toggle_card()
  end, { desc = "Show or hide the floating code tour narration card" })

  vim.api.nvim_create_user_command("AgentTourFocus", function()
    require("agent-nvim.tour").focus_card()
  end, { desc = "Focus the floating code tour narration card" })

  vim.api.nvim_create_user_command("AgentTourAsk", function(cmd_opts)
    require("agent-nvim.tour").ask(cmd_opts.args)
  end, { desc = "Ask acp-chat a question about the current code tour stop", nargs = "*" })

  vim.api.nvim_create_user_command("AgentTourSave", function(cmd_opts)
    local ok, err = require("agent-nvim.tour").save(cmd_opts.args)
    if not ok and err then
      vim.notify("AgentTour: " .. err, vim.log.levels.WARN)
    end
  end, { desc = "Save the active code tour to a JSON file", nargs = "?", complete = "file" })

  vim.api.nvim_create_user_command("AgentTourLoad", function(cmd_opts)
    local res, err = require("agent-nvim.tour").load(cmd_opts.args)
    if not res and err then
      vim.notify("AgentTour: " .. err, vim.log.levels.WARN)
    end
  end, { desc = "Load and start a saved JSON code tour", nargs = 1, complete = "file" })

  vim.api.nvim_create_user_command("AgentTourClose", function()
    require("agent-nvim.tour").close()
  end, { desc = "Close the active code tour and clear highlights" })

  local function complete_git_refs(arglead)
    local refs = vim.fn.systemlist({
      "git",
      "for-each-ref",
      "--format=%(refname:short)",
      "refs/heads",
      "refs/remotes",
    })
    if vim.v.shell_error ~= 0 then
      return {}
    end
    local out = {}
    for _, ref in ipairs(refs) do
      if arglead == "" or vim.startswith(ref, arglead) then
        table.insert(out, ref)
      end
    end
    return out
  end

  vim.api.nvim_create_user_command("AgentReviewBranch", function(cmd_opts)
    local base = vim.trim(cmd_opts.args or "")
    require("agent-nvim.review_flow").start({ base = base ~= "" and base or nil })
  end, {
    desc = "Review committed branch changes against a base and open a review buffer",
    nargs = "?",
    complete = complete_git_refs,
  })

  -- Compatibility alias: old command now uses the same deterministic scope
  -- resolver and asks for the tour automatically after the review.
  vim.api.nvim_create_user_command("AgentReviewTour", function(cmd_opts)
    local base = vim.trim(cmd_opts.args or "")
    require("agent-nvim.review_flow").start({ base = base ~= "" and base or nil, tour = "always" })
  end, {
    desc = "Review a branch and launch an interactive code tour (alias)",
    nargs = "?",
    complete = complete_git_refs,
  })

  vim.api.nvim_create_user_command("AgentReviewChat", function()
    require("agent-nvim.review_flow").open_context_chat()
  end, {
    desc = "Open a chat with the current review/tour context",
  })

  vim.keymap.set("n", "<leader>ab", function()
    require("agent-nvim.review_flow").start()
  end, { desc = "AI review of current branch" })

  vim.keymap.set("n", "<leader>aa", function()
    require("agent-nvim.chat").open()
  end, { desc = "Open acp-chat" })
  vim.keymap.set("n", "<leader>at", function()
    require("agent-nvim.chat").toggle()
  end, { desc = "Toggle acp-chat" })
  -- Normal + terminal mode toggle (like NvChad's <A-h>/<A-v> terminals), so it
  -- also works from inside the chat composer and other terminals.
  local toggle_key = (M.config.chat or {}).toggle_key
  if type(toggle_key) == "string" and toggle_key ~= "" then
    vim.keymap.set({ "n", "t" }, toggle_key, function()
      require("agent-nvim.chat").toggle()
    end, { desc = "Toggle acp-chat" })
  end

  -- Spawn `goose acp` and run a single end-to-end turn:
  -- initialize -> session/new -> session/prompt -> dump streamed updates.
  -- Verification only; the real chat UI lives in agent-nvim.chat.
  vim.api.nvim_create_user_command("McpAcpTest", function(cmd_opts)
    local AcpSession = require("agent-nvim.acp.session")
    local prompt = cmd_opts.args ~= "" and cmd_opts.args or "Say hello in one short sentence."
    local sess = AcpSession.new({
      spawn = {
        command = "goose",
        args = { "acp", "--no-builtins" },
      },
      cwd = vim.fn.getcwd(),
      plugin_dir = M.plugin_dir(),
      include_bridge = true,
      client_info = { name = "agent-nvim", version = M.version },
      on_status = function(state, info)
        vim.notify(string.format("[acp] %s: %s", state, vim.inspect(info)), vim.log.levels.INFO)
      end,
      on_update = function(params)
        local update = params and params.update or {}
        local kind = update.sessionUpdate or "?"
        if kind == "agent_message_chunk" or kind == "agent_thought_chunk" then
          local text = update.content and update.content.text or ""
          vim.notify(string.format("[acp:%s] %s", kind, text), vim.log.levels.INFO)
        else
          vim.notify(string.format("[acp:%s] %s", kind, vim.inspect(update)), vim.log.levels.INFO)
        end
      end,
      on_stderr = function(line)
        vim.notify("[acp:stderr] " .. line, vim.log.levels.DEBUG)
      end,
    })
    sess:start(function(err)
      if err then
        sess:stop()
        return
      end
      sess:create(function(create_err)
        if create_err then
          sess:stop()
          return
        end
        sess:prompt({ { type = "text", text = prompt } }, function(prompt_err, stop_reason)
          vim.notify(
            string.format(
              "[acp] turn done: stop_reason=%s err=%s",
              tostring(stop_reason),
              tostring(prompt_err and prompt_err.message)
            ),
            vim.log.levels.INFO
          )
          vim.defer_fn(function()
            sess:stop()
          end, 200)
        end)
      end)
    end)
  end, { desc = "Spawn goose acp and run one turn end-to-end (verification)", nargs = "?" })

  -- Spawn the stdio bridge as a child process and run a single initialize
  -- round-trip. Useful for verifying the bridge wire-up without involving
  -- a real ACP agent.
  vim.api.nvim_create_user_command("McpBridgeTest", function()
    local bridge = require("agent-nvim.bridge")
    local plugin_dir = M.plugin_dir()
    local script = plugin_dir .. "/bin/agent-stdio-bridge.lua"
    local servername = vim.v.servername
    if not servername or servername == "" then
      vim.notify(
        "McpBridgeTest: nvim has no RPC servername (start with --listen or in a regular UI)",
        vim.log.levels.ERROR
      )
      return
    end
    local token = bridge.mint("test-spawn")
    local cmd = { vim.v.progpath, "--headless", "-l", script }
    local stdout_buf, stderr_buf = "", ""
    local job = vim.system(cmd, {
      env = {
        AGENT_NVIM_TARGET = servername,
        AGENT_NVIM_AUTH = token,
        PATH = vim.env.PATH,
        HOME = vim.env.HOME,
      },
      stdin = true,
      stdout = function(_, data)
        if data then
          stdout_buf = stdout_buf .. data
        end
      end,
      stderr = function(_, data)
        if data then
          stderr_buf = stderr_buf .. data
        end
      end,
    }, function(result)
      vim.schedule(function()
        bridge.revoke(token)
        vim.notify(
          string.format(
            "McpBridgeTest done (exit=%d)\nstdout:\n%s\nstderr:\n%s",
            result.code or -1,
            stdout_buf,
            stderr_buf
          ),
          vim.log.levels.INFO
        )
      end)
    end)
    -- Send an initialize frame, then close stdin so the bridge exits.
    local frame = require("agent-nvim.json").encode({
      jsonrpc = "2.0",
      id = 1,
      method = "initialize",
      params = {
        protocolVersion = require("agent-nvim.mcp.protocol").LATEST_LEGACY_PROTOCOL_VERSION,
        capabilities = {},
        clientInfo = { name = "mcp-bridge-test", version = "1" },
      },
    }) .. "\n"
    job:write(frame)
    job:write(nil) -- close stdin
  end, { desc = "Spawn the stdio MCP bridge and run an initialize round-trip" })

  -- Clean up lockfile and stop server on nvim exit. Without this, a kill -9
  -- or unclean shutdown leaves the lockfile behind; gc_stale on next startup
  -- handles that, but graceful shutdown should clean up immediately.
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("agent_nvim_shutdown", { clear = true }),
    callback = function()
      pcall(function()
        require("agent-nvim.chat").shutdown()
      end)
      pcall(function()
        require("agent-nvim.acp.pool").shutdown_all({ sync = true })
      end)
      pcall(M.stop)
    end,
  })

  if M.config.auto_start then
    vim.defer_fn(function()
      M.start()
    end, 100)
  end

  -- Sampling-dependent features (keymaps, completion) are managed by the lifecycle module.
  -- They register when a capable client connects, deregister when it disconnects.
  -- We kick a check after a short delay to handle clients that connect immediately.
  vim.defer_fn(function()
    local lifecycle = require("agent-nvim.sampling_lifecycle")
    lifecycle.on_session_ready()
  end, 500)
end

function M.start()
  local server = require("agent-nvim.server")
  server.start(M.config.host, M.config.port)
end

function M.stop()
  local server = require("agent-nvim.server")
  server.stop()
end

--- Returns the plugin's root directory (parent of lua/).
--- Used to locate bin/agent-stdio-bridge.lua and prompts/templates.
function M.plugin_dir()
  -- debug.getinfo gives us the path of this file: <root>/lua/agent-nvim/init.lua
  local source = debug.getinfo(1, "S").source
  if source:sub(1, 1) == "@" then
    source = source:sub(2)
  end
  -- Walk up: init.lua -> agent-nvim -> lua -> <plugin-root>
  return vim.fn.fnamemodify(source, ":p:h:h:h")
end

return M
