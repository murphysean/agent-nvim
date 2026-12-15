--- Deterministic Git scope resolution for code reviews.
---
--- A review scope names exact commits/trees so the agent does not have to infer
--- what "my branch versus its base" means. Branch reviews compare the
--- merge-base with the base ref to HEAD; working-tree edits are reported but
--- not included.

local M = {}

local function trim(s)
  return vim.trim(s or "")
end

local function git(args, cwd)
  local cmd = { "git" }
  vim.list_extend(cmd, args)
  local ok, res = pcall(function()
    return vim.system(cmd, { cwd = cwd, text = true, timeout = 5000 }):wait()
  end)
  if not ok or not res then
    return nil, "failed to run git"
  end
  if res.code ~= 0 then
    local err = trim(res.stderr)
    if err == "" then
      err = trim(res.stdout)
    end
    return nil, err ~= "" and err or ("git exited with code " .. tostring(res.code))
  end
  return trim(res.stdout)
end

local function verify_commit(ref, cwd)
  if type(ref) ~= "string" or ref == "" then
    return nil
  end
  return git({ "rev-parse", "--verify", "--end-of-options", ref .. "^{commit}" }, cwd)
end

local function configured_base()
  local ok, plugin = pcall(require, "agent-nvim")
  local cfg = ok and plugin.config or {}
  local review_cfg = cfg.code_review or {}
  local base = review_cfg.default_base
  if type(base) == "string" and base ~= "" then
    return base
  end
  return nil
end

--- Resolve the repository root for `cwd`.
function M.repo_root(cwd)
  cwd = cwd or vim.fn.getcwd()
  return git({ "rev-parse", "--show-toplevel" }, cwd)
end

--- Resolve the base ref for a branch review.
--- Order: explicit arg, code_review.default_base, origin/HEAD, common defaults.
function M.resolve_base(explicit, cwd)
  cwd = cwd or vim.fn.getcwd()

  if explicit and explicit ~= "" then
    local oid = verify_commit(explicit, cwd)
    if not oid then
      return nil, "base ref does not resolve to a commit: " .. explicit
    end
    return explicit
  end

  local configured = configured_base()
  if configured then
    local oid = verify_commit(configured, cwd)
    if not oid then
      return nil, "configured code_review.default_base does not resolve: " .. configured
    end
    return configured
  end

  local origin_head = git({ "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD" }, cwd)
  if origin_head and origin_head ~= "" and verify_commit(origin_head, cwd) then
    return origin_head
  end

  for _, candidate in ipairs({ "origin/main", "main", "origin/master", "master" }) do
    if verify_commit(candidate, cwd) then
      return candidate
    end
  end

  return nil, "could not determine a base branch; pass one explicitly (e.g. :AgentReviewBranch main)"
end

local function head_name(cwd, head_ref)
  if head_ref and head_ref ~= "HEAD" then
    local name = git({ "rev-parse", "--abbrev-ref", head_ref }, cwd)
    if name and name ~= "" and name ~= "HEAD" and not (name:match("^%x+$") and #name == 40) then
      return name, false
    end
    local short = git({ "rev-parse", "--short", head_ref }, cwd)
    return short and short ~= "" and short or head_ref, true
  end
  local branch = git({ "symbolic-ref", "--quiet", "--short", "HEAD" }, cwd)
  if branch and branch ~= "" then
    return branch, false
  end
  local short = git({ "rev-parse", "--short", "HEAD" }, cwd)
  return short and short ~= "" and short or "HEAD", true
end

local function changed_files(cwd, from_oid, to_oid)
  local raw = git({ "diff", "--name-status", "-M", "--no-color", from_oid, to_oid }, cwd)
  local files = {}
  for line in (raw or ""):gmatch("[^\n]+") do
    local parts = vim.split(line, "\t", { plain = true })
    local status = parts[1]
    if status and status ~= "" then
      local path = parts[#parts]
      table.insert(files, {
        status = status,
        path = path,
        old_path = #parts >= 3 and parts[2] or nil,
      })
    end
  end
  return files
end

local function commit_log(cwd, from_oid, to_oid)
  local raw = git({ "log", "--format=%h%x09%s", from_oid .. ".." .. to_oid }, cwd)
  local commits = {}
  for line in (raw or ""):gmatch("[^\n]+") do
    local short, subject = line:match("^([^	]+)\t(.*)$")
    if short then
      table.insert(commits, { short = short, subject = subject })
    end
  end
  return commits
end

--- Resolve a committed branch review.
--- opts: { base?: string, head?: string, cwd?: string }
---@return table|nil scope, string|nil err
function M.resolve_branch(opts)
  opts = opts or {}
  local cwd = opts.cwd or vim.fn.getcwd()
  local head_ref = (type(opts.head) == "string" and opts.head ~= "") and opts.head or "HEAD"

  local root, root_err = M.repo_root(cwd)
  if not root then
    return nil, "not a git repository: " .. tostring(root_err)
  end
  cwd = root

  local head_oid, head_err = verify_commit(head_ref, cwd)
  if not head_oid then
    return nil, head_ref .. " does not resolve to a commit: " .. tostring(head_err)
  end

  local base_ref, base_err = M.resolve_base(opts.base, cwd)
  if not base_ref then
    return nil, base_err
  end
  local base_oid = verify_commit(base_ref, cwd)
  if not base_oid then
    return nil, "base ref does not resolve to a commit: " .. base_ref
  end

  local merge_base = git({ "merge-base", base_oid, head_oid }, cwd)
  if not merge_base or merge_base == "" then
    return nil, string.format("no merge base between %s and %s", base_ref, head_ref)
  end

  local name, detached = head_name(cwd, head_ref)
  local files = changed_files(cwd, merge_base, head_oid)
  local commits = commit_log(cwd, merge_base, head_oid)
  local stat = git({ "diff", "--stat", "--no-color", merge_base, head_oid }, cwd) or ""
  local shortstat = git({ "diff", "--shortstat", "--no-color", merge_base, head_oid }, cwd) or ""
  local dirty = (git({ "status", "--porcelain" }, cwd) or "") ~= ""
  local count_raw = git({ "rev-list", "--count", merge_base .. ".." .. head_oid }, cwd) or "0"

  return {
    kind = "branch",
    repo_root = root,
    base_ref = base_ref,
    base_oid = base_oid,
    head_ref = head_ref,
    head_name = name,
    head_detached = detached,
    head_oid = head_oid,
    merge_base = merge_base,
    files = files,
    commits = commits,
    commit_count = tonumber(count_raw) or #commits,
    stat = stat,
    shortstat = shortstat,
    worktree_dirty = dirty,
    empty = #files == 0,
  }
end

local function file_lines(scope)
  local out = {}
  for _, f in ipairs(scope.files or {}) do
    if f.old_path then
      table.insert(out, string.format("  %s %s -> %s", f.status, f.old_path, f.path))
    else
      table.insert(out, string.format("  %s %s", f.status, f.path))
    end
  end
  return out
end

local function commit_lines(scope)
  local out = {}
  for _, c in ipairs(scope.commits or {}) do
    table.insert(out, string.format("  %s %s", c.short, c.subject))
  end
  return out
end

--- Stable, exact scope context shared by all review prompts.
function M.prompt_context(scope)
  local lines = {
    "## Resolved Review Scope",
    string.format("- Repository: `%s`", scope.repo_root),
    string.format("- Branch: `%s`", scope.head_name or scope.head_ref),
    string.format("- Base: `%s`", scope.base_ref),
    string.format("- Merge base: `%s`", scope.merge_base),
    string.format("- HEAD: `%s`", scope.head_oid),
    string.format("- Commits: %d", scope.commit_count or 0),
    string.format("- Files changed: %d", #(scope.files or {})),
    string.format("- Worktree dirty: %s", scope.worktree_dirty and "yes" or "no"),
    "",
    "### Exact Diff Commands",
    string.format("Use `git diff --no-color %s %s` for the complete committed diff.", scope.merge_base, scope.head_oid),
    string.format("Use `git diff --no-color %s %s -- <path>` for one file.", scope.merge_base, scope.head_oid),
    string.format("Use `git show %s:<path>` for the base version of a file.", scope.merge_base),
    "Do not substitute `git diff <base>`; it can include unrelated base-branch and worktree changes.",
    "",
    "### Commits",
  }
  vim.list_extend(lines, commit_lines(scope))
  table.insert(lines, "")
  table.insert(lines, "### Changed Files")
  vim.list_extend(lines, file_lines(scope))
  if scope.shortstat and scope.shortstat ~= "" then
    table.insert(lines, "")
    table.insert(lines, "### Diff Stat")
    table.insert(lines, scope.shortstat)
  end
  return table.concat(lines, "\n")
end

return M
