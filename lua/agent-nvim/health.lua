local M = {}

function M.check()
  vim.health.start("agent-nvim")

  -- Plugin version
  local plugin = require("agent-nvim")
  vim.health.info("Version: " .. plugin.version)

  -- MCP protocol revisions
  local protocol = require("agent-nvim.mcp.protocol")
  local versions = protocol.supported_versions()
  vim.health.info("MCP protocol: " .. versions[1] .. " (supported: " .. table.concat(versions, ", ") .. ")")
  if protocol.protocol_2026_enabled() then
    vim.health.ok("Stateless 2026-07-28 support enabled (server/discover, per-request _meta, subscriptions/listen)")
  else
    vim.health.warn("Stateless 2026-07-28 support disabled (config.protocol_2026 = false)")
  end

  -- Multi Round-Trip Requests: how a modern request asks the client for input
  local ok_mrtr, mrtr = pcall(require, "agent-nvim.mcp.mrtr")
  if ok_mrtr then
    vim.health.ok(
      string.format(
        "MRTR enabled (input_required on tools/call, prompts/get, resources/read; requestState signed, %d min TTL)",
        math.floor(mrtr.STATE_TTL_MS / 60000)
      )
    )
    if plugin.config.review_via_client == false then
      vim.health.info("Edit review: in-buffer keymaps (config.review_via_client = false)")
    else
      vim.health.info("Edit review: client-side elicitation when the peer declares it, in-buffer keymaps otherwise")
    end
  end

  -- Server status
  local server = require("agent-nvim.server")
  if server.is_running() then
    vim.health.ok("MCP server running at " .. server.url())
    vim.health.info("Port: " .. tostring(server.port()))
  else
    vim.health.warn("MCP server is not running (use :McpStart)")
  end

  -- Active sessions
  local ok_sessions, sessions = pcall(require, "agent-nvim.sessions")
  if ok_sessions then
    local count = sessions.count()
    if count > 0 then
      vim.health.ok(count .. " active MCP session(s)")
      for _, s in ipairs(sessions.list()) do
        local sub_count = s.subscriptions and #s.subscriptions or 0
        vim.health.info("  Session " .. s.id .. " (" .. sub_count .. " subscriptions)")
      end
    else
      vim.health.info("No MCP clients connected")
    end
  else
    vim.health.warn("Could not load session module")
  end

  -- Modern (2026-07-28) subscription streams
  local ok_subscriptions, subscriptions = pcall(require, "agent-nvim.mcp.subscriptions")
  if ok_subscriptions then
    local count = subscriptions.count()
    if count > 0 then
      vim.health.ok(count .. " active subscription stream(s)")
      for _, s in ipairs(subscriptions.list()) do
        local kinds = vim.tbl_keys(s.notifications)
        table.sort(kinds)
        vim.health.info("  Subscription " .. tostring(s.id) .. ": " .. table.concat(kinds, ", "))
      end
    else
      vim.health.info("No subscription streams open")
    end
  end

  -- AI assist: which backend the keymaps would use right now
  local lifecycle = require("agent-nvim.sampling_lifecycle")
  local ok_backend, assist_backend = pcall(require, "agent-nvim.assist_backend")
  local backend = ok_backend and assist_backend.resolve() or nil
  if backend == nil then
    vim.health.info("AI assist unavailable (no sampling-capable client and no acp.command)")
  else
    local label = backend == "sampling" and "MCP client sampling"
      or string.format("ACP one-shot (%s)", tostring((plugin.config or {}).acp.command))
    if lifecycle.is_active() then
      vim.health.ok("AI assist active: " .. label)
    else
      vim.health.warn("AI assist backend available (" .. label .. ") but the keymaps are not registered")
    end
  end

  -- ACP agent
  local cfg = plugin.config or {}
  if cfg.acp and cfg.acp.command then
    local cmd = cfg.acp.command
    if vim.fn.executable(cmd) == 1 then
      vim.health.ok("ACP agent found: " .. cmd)
      -- First line only: some agents print a licence banner after the version.
      local out = vim.fn.system({ cmd, "--version" })
      local version = vim.split(out or "", "\n", { plain = true })[1] or ""
      if vim.v.shell_error == 0 and version ~= "" then
        vim.health.info("  " .. version)
      end
    else
      vim.health.error("ACP agent not found: " .. cmd, {
        "Install goose: https://github.com/block/goose",
        "Or set config.acp.command to your agent binary",
      })
    end
  else
    vim.health.info("ACP chat disabled (config.acp not set)")
  end

  -- Chat sessions & terminal composer
  local chat_sessions = require("agent-nvim.chat.sessions")
  local chat_list = chat_sessions.list()
  local has_nvterm = pcall(require, "nvchad.term")
  vim.health.info(
    "Chat terminal host: " .. (has_nvterm and "nvchad.term ('bo sp')" or "standard botright terminal split")
  )
  if #chat_list > 0 then
    vim.health.ok(#chat_list .. " chat session(s)")
    for _, c in ipairs(chat_list) do
      local state = c.session and c.session:state() or "?"
      local busy = (c.session and c.session:is_busy()) and ", streaming" or ""
      local q = (c.pending_queue and #c.pending_queue > 0) and string.format(", queued=%d", #c.pending_queue) or ""
      vim.health.info("  Chat " .. c.id .. " [" .. state .. busy .. q .. "]")
    end
  else
    vim.health.info("No chat sessions")
  end

  local ok_pool, acp_pool = pcall(require, "agent-nvim.acp.pool")
  if ok_pool then
    local conns = acp_pool.list()
    if #conns > 0 then
      vim.health.ok(string.format("%d pooled ACP connection(s)", #conns))
      for _, p in ipairs(conns) do
        vim.health.info(string.format("  %s [%s, %d active session(s)]", p.command, p.state, p.sessions))
      end
    end
  end

  -- Tool defaults
  local tcfg = require("agent-nvim.tools.format").cfg()
  vim.health.info(
    string.format(
      "Tools: buffer-first (buflisted=%s, read_limit=%d, list_limit=%d, search_limit=%d, exec_max_lines=%d)",
      tostring(tcfg.buflisted),
      tcfg.read_limit,
      tcfg.list_limit,
      tcfg.search_limit,
      tcfg.exec_max_lines
    )
  )

  -- Neovim servername (needed for stdio bridge fallback)
  local servername = vim.v.servername
  if servername and servername ~= "" then
    vim.health.ok("Neovim RPC socket: " .. servername)
  else
    vim.health.info("No RPC servername (stdio bridge fallback unavailable)")
  end

  -- Lockfile
  local ok_lf, lockfile = pcall(require, "agent-nvim.lockfile")
  if ok_lf then
    local lf_path = lockfile.path()
    if lf_path and vim.fn.filereadable(lf_path) == 1 then
      vim.health.info("Lockfile: " .. lf_path)
    end
  end
end

return M
