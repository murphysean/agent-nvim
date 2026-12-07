-- Single source of truth for the plugin version.
--
-- Keep this in sync with the release tag. It is consumed by:
--   * lua/agent-nvim/init.lua           (M.version, ACP client_info, :McpStatus)
--   * lua/agent-nvim/mcp/protocol.lua   (MCP serverInfo.version)
return "1.1.0"
