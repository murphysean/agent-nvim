local registry = require("agent-nvim.mcp.registry")
local util = require("agent-nvim.util")
local format = require("agent-nvim.tools.format")

local function code_execution_allowed()
  local config = require("agent-nvim").config
  return config.allow_code_execution ~= false
end

registry.register("nvim_exec", {
  annotations = {
    title = "Execute Ex Command",
    readOnlyHint = false,
    destructiveHint = true,
    idempotentHint = false,
    openWorldHint = true,
  },
  description = "Execute a Neovim Ex command and return condensed output (capped at `exec_max_lines` unless max_lines or verbose=true). WARNING: executes arbitrary code. Disable with allow_code_execution = false.",
  inputSchema = {
    type = "object",
    properties = {
      command = {
        type = "string",
        description = "The Ex command to execute (without the leading ':')",
      },
      max_lines = {
        type = "integer",
        description = "Max output lines. Default: config.tools.exec_max_lines (80).",
      },
      verbose = {
        type = "boolean",
        description = "Return full untruncated command output. Default false.",
      },
    },
    required = { "command" },
  },
}, function(args)
  if not code_execution_allowed() then
    error("Code execution is disabled (allow_code_execution = false)")
  end
  local output = vim.api.nvim_exec2(args.command, { output = true })
  local raw = output.output or ""
  if raw == "" then
    return "OK"
  end
  return format.truncate_output(raw, {
    max_lines = args.max_lines,
    verbose = args.verbose == true,
  })
end)

registry.register("nvim_eval", {
  annotations = {
    title = "Evaluate Vimscript",
    readOnlyHint = false,
    destructiveHint = true,
    idempotentHint = false,
    openWorldHint = true,
  },
  description = "Evaluate a Vimscript expression and return condensed result. WARNING: can execute arbitrary code. Disable with allow_code_execution = false.",
  inputSchema = {
    type = "object",
    properties = {
      expr = {
        type = "string",
        description = "Vimscript expression to evaluate",
      },
      verbose = {
        type = "boolean",
        description = "Return full untruncated result. Default false.",
      },
    },
    required = { "expr" },
  },
}, function(args)
  if not code_execution_allowed() then
    error("Code execution is disabled (allow_code_execution = false)")
  end
  local result = vim.fn.eval(args.expr)
  local text = type(result) == "string" and result or vim.json.encode(result)
  return format.truncate_output(text, { verbose = args.verbose == true })
end)

registry.register("lua_exec", {
  annotations = {
    title = "Execute Lua Code",
    readOnlyHint = false,
    destructiveHint = true,
    idempotentHint = false,
    openWorldHint = true,
  },
  description = "Execute Lua code in the Neovim runtime. Assign to `result` to return a value (condensed unless verbose=true). WARNING: unsandboxed code execution. Disable with allow_code_execution = false.",
  inputSchema = {
    type = "object",
    properties = {
      code = {
        type = "string",
        description = "Lua code to execute",
      },
      verbose = {
        type = "boolean",
        description = "Return full untruncated result. Default false.",
      },
    },
    required = { "code" },
  },
}, function(args)
  if not code_execution_allowed() then
    error("Code execution is disabled (allow_code_execution = false)")
  end
  local chunk, err = load("local result; " .. args.code .. "; return result")
  if not chunk then
    error("Lua syntax error: " .. (err or "unknown"))
  end
  local ok, result = pcall(chunk)
  if not ok then
    error("Lua runtime error: " .. tostring(result))
  end
  if result == nil then
    return "OK"
  end
  local text = type(result) == "string" and result or vim.json.encode(result)
  return format.truncate_output(text, { verbose = args.verbose == true })
end)

registry.register("keymap_list", {
  annotations = {
    title = "List Keymaps",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "List keymaps for a mode in condensed 1-line form, capped at `search_limit` by default. Use `filter` to narrow by key or description.",
  inputSchema = {
    type = "object",
    properties = {
      mode = {
        type = "string",
        description = "Mode: 'n' (normal), 'i' (insert), 'v' (visual), 't' (terminal), etc. Default 'n'.",
      },
      buffer_local = {
        type = "boolean",
        description = "Only show buffer-local keymaps for the active code buffer. Default false.",
      },
      filter = {
        type = "string",
        description = "Case-insensitive substring filter matched against lhs, desc, or rhs.",
      },
      limit = {
        type = "integer",
        description = "Maximum keymaps to return. Default: config.tools.search_limit (50).",
      },
      verbose = {
        type = "boolean",
        description = "Include full rhs mappings and disable default cap. Default false.",
      },
    },
  },
}, function(args)
  local mode = args.mode or "n"
  local maps = args.buffer_local and vim.api.nvim_buf_get_keymap(util.code_buf(), mode) or vim.api.nvim_get_keymap(mode)
  local needle = args.filter and args.filter:lower() or nil
  local verbose = args.verbose == true
  local lines = {}

  for _, map in ipairs(maps) do
    local lhs = map.lhs or ""
    local rhs = map.rhs or (map.callback and "<Lua>") or ""
    local desc = map.desc or ""
    local keep = true
    if needle then
      local hay = (lhs .. " " .. desc .. " " .. rhs):lower()
      keep = hay:find(needle, 1, true) ~= nil
    end
    if keep then
      local scope = (map.buffer and map.buffer ~= 0) and " [buf]" or ""
      if verbose then
        local detail = desc ~= "" and (desc .. " (" .. rhs .. ")") or rhs
        table.insert(lines, string.format("%s  %-16s %s%s", mode, lhs, detail, scope))
      else
        local label = desc ~= "" and desc or format.clip_line(rhs, 60, false)
        table.insert(lines, string.format("%s  %-16s %s%s", mode, lhs, label, scope))
      end
    end
  end

  table.sort(lines)
  return format.join_capped(lines, {
    limit = args.limit,
    default_limit = format.cfg().search_limit,
    verbose = verbose,
    empty = "No matching keymaps",
    hint = "pass filter='<key>' or limit/verbose=true",
  })
end)

registry.register("user_command_list", {
  annotations = {
    title = "List Commands",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "List user-defined commands in condensed 1-line form, capped at `search_limit` by default. Use `filter` to search commands.",
  inputSchema = {
    type = "object",
    properties = {
      buffer_local = {
        type = "boolean",
        description = "Only show buffer-local commands on the active code buffer. Default false.",
      },
      filter = {
        type = "string",
        description = "Case-insensitive substring filter matched against command name or definition.",
      },
      limit = {
        type = "integer",
        description = "Maximum commands to return. Default: config.tools.search_limit (50).",
      },
      verbose = {
        type = "boolean",
        description = "Return all commands uncapped with full definitions. Default false.",
      },
    },
  },
}, function(args)
  local cmds = args.buffer_local and vim.api.nvim_buf_get_commands(util.code_buf(), {}) or vim.api.nvim_get_commands({})
  local needle = args.filter and args.filter:lower() or nil
  local verbose = args.verbose == true
  local names = {}
  for name in pairs(cmds) do
    table.insert(names, name)
  end
  table.sort(names)

  local lines = {}
  for _, name in ipairs(names) do
    local cmd = cmds[name]
    local def = cmd.definition or ""
    local keep = true
    if needle then
      keep = (name .. " " .. def):lower():find(needle, 1, true) ~= nil
    end
    if keep then
      local detail = verbose and def or format.clip_line(def, 80, false)
      local suffix = detail ~= "" and (" — " .. detail) or ""
      table.insert(lines, string.format(":%s (%s)%s", name, cmd.nargs or "0", suffix))
    end
  end

  return format.join_capped(lines, {
    limit = args.limit,
    default_limit = format.cfg().search_limit,
    verbose = verbose,
    empty = "No matching commands",
    hint = "pass filter='<name>' or limit/verbose=true",
  })
end)

registry.register("option_get", {
  annotations = {
    title = "Get Option",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get the value of a Neovim option",
  inputSchema = {
    type = "object",
    properties = {
      name = {
        type = "string",
        description = "Option name (e.g. 'shiftwidth', 'filetype', 'expandtab')",
      },
      scope = {
        type = "string",
        enum = { "global", "local" },
        description = "Option scope. Default: effective value on active code buffer.",
      },
    },
    required = { "name" },
  },
}, function(args)
  local opts = {}
  if args.scope == "global" then
    opts.scope = "global"
  else
    opts.buf = util.code_buf()
  end

  local ok, value = pcall(vim.api.nvim_get_option_value, args.name, opts)
  if not ok then
    value = vim.api.nvim_get_option_value(args.name, {})
  end
  return string.format("%s = %s", args.name, vim.inspect(value))
end)

registry.register("option_set", {
  annotations = {
    title = "Set Option",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = true,
    openWorldHint = false,
  },
  description = "Set a Neovim option value",
  inputSchema = {
    type = "object",
    properties = {
      name = {
        type = "string",
        description = "Option name",
      },
      value = {
        description = "Value to set (type depends on the option)",
      },
      scope = {
        type = "string",
        enum = { "global", "local" },
        description = "Option scope. Default: local to active code buffer.",
      },
    },
    required = { "name", "value" },
  },
}, function(args)
  local opts = {}
  if args.scope == "global" then
    opts.scope = "global"
  else
    opts.buf = util.code_buf()
  end

  vim.api.nvim_set_option_value(args.name, args.value, opts)
  return string.format("%s = %s", args.name, vim.inspect(args.value))
end)

registry.register("notify", {
  annotations = {
    title = "Show Notification",
    readOnlyHint = false,
    destructiveHint = false,
    idempotentHint = false,
    openWorldHint = false,
  },
  description = "Show a notification message to the user in Neovim",
  inputSchema = {
    type = "object",
    properties = {
      message = {
        type = "string",
        description = "Message to display",
      },
      level = {
        type = "string",
        enum = { "info", "warn", "error" },
        description = "Notification level. Default: info.",
      },
    },
    required = { "message" },
  },
}, function(args)
  local levels = {
    info = vim.log.levels.INFO,
    warn = vim.log.levels.WARN,
    error = vim.log.levels.ERROR,
  }
  local level = levels[args.level or "info"]
  vim.notify(args.message, level)
  return "Notification sent"
end)

registry.register("nvim_info", {
  annotations = {
    title = "Neovim Info",
    readOnlyHint = true,
    openWorldHint = false,
  },
  description = "Get concise Neovim instance info (version, cwd, plugin count). Pass verbose=true to list all loaded plugin names.",
  inputSchema = {
    type = "object",
    properties = {
      verbose = {
        type = "boolean",
        description = "Include full list of installed/loaded plugins. Default false.",
      },
    },
  },
}, function(args)
  local version = vim.version()
  local ver_str = string.format("%d.%d.%d", version.major, version.minor, version.patch)
  local plugins = {}

  local lazy_ok, lazy = pcall(require, "lazy")
  if lazy_ok then
    for _, plugin in ipairs(lazy.plugins()) do
      table.insert(plugins, plugin.name or plugin[1])
    end
  else
    local packpath = vim.o.packpath
    if packpath then
      for _, path in ipairs(vim.split(packpath, ",")) do
        for _, dir in ipairs(vim.fn.glob(path .. "/pack/*/start/*", false, true)) do
          table.insert(plugins, vim.fn.fnamemodify(dir, ":t"))
        end
        for _, dir in ipairs(vim.fn.glob(path .. "/pack/*/opt/*", false, true)) do
          table.insert(plugins, vim.fn.fnamemodify(dir, ":t") .. " (opt)")
        end
      end
    end
  end
  table.sort(plugins)

  local summary = string.format("Neovim %s | cwd: %s | plugins: %d", ver_str, vim.fn.getcwd(), #plugins)
  if args and args.verbose and #plugins > 0 then
    return summary .. "\n" .. table.concat(plugins, ", ")
  end
  return summary
end)
