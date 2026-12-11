--- Spawn-argument handling for ACP agents.
---
--- agent-nvim's chat/assist spawn goose as an ACP server and hand it exactly
--- one tool surface: the nvim tools exposed through the MCP bridge. goose's
--- builtin extension suite (developer/editor/shell tools, etc.) must stay off
--- or the agent gets a second, competing tool surface. goose only stays
--- builtin-free when launched with `--no-builtins`, so every goose spawn in
--- this plugin funnels through `for_command` below — even if a user overrides
--- `acp.args` in setup() with a bare `{ "acp" }`.
---
--- `--no-builtins` and `--with-builtin <name>` compose: with both, goose
--- loads only the listed builtins. `--no-builtins` alone is what we want.
--- The flag is goose-specific, so it is only injected for goose-like commands;
--- a custom non-goose `acp.command` gets its args back untouched.

local M = {}

local FLAG = "--no-builtins"

--- Return a copy of `args` guaranteed to include `--no-builtins`.
--- Defaults to { "acp", "--no-builtins" } when args is nil. The flag is
--- inserted directly after the `acp` subcommand (or appended otherwise).
function M.with_no_builtins(args)
  args = args or { "acp" }
  for _, a in ipairs(args) do
    if a == FLAG then
      return vim.list_extend({}, args)
    end
  end
  local out = vim.list_extend({}, args)
  for i, a in ipairs(out) do
    if a == "acp" then
      table.insert(out, i + 1, FLAG)
      return out
    end
  end
  table.insert(out, FLAG)
  return out
end

--- Enforce `--no-builtins` for goose-like commands, pass others through.
--- `command` is the executable as configured (may contain a path).
function M.for_command(command, args)
  local base = (command or "goose"):match("[^/]+$") or ""
  if base:match("^goose") then
    return M.with_no_builtins(args)
  end
  return vim.list_extend({}, args or { "acp" })
end

return M
