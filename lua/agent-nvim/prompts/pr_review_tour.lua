local prompts = require("agent-nvim.mcp.prompts")

--- "pr-review-tour" prompt: A guided, interactive code review experience.
--- The agent transforms Neovim into a presentation environment, walking the user
--- through a PR or branch diff like a narrated slideshow — diff views, annotations,
--- architectural commentary, and navigation waypoints.
prompts.register("pr-review-tour", {
  description = "Interactive PR review tour. The agent reads a git diff (branch or PR), enriches it with LSP/diagnostics, and launches a native Neovim tour via `tour_start` — highlighting ranges, rendering inline annotations, and displaying a floating narration card as you step locally with ]t / [t.",
  arguments = {
    {
      name = "target",
      description = "What to review: a branch name (compared against current), a commit range ('abc..def'), or 'staged' for staged changes. Defaults to comparing against main/master.",
      required = false,
    },
    {
      name = "style",
      description = "Tour style: 'thorough' (every hunk, deep analysis), 'highlights' (key changes only, skip boilerplate), or 'security' (focus on security-relevant changes)",
      required = false,
    },
    {
      name = "persona",
      description = "Reviewer persona: 'architect' (system design focus), 'mentor' (educational, explains patterns), 'critic' (finds issues aggressively), or 'storyteller' (narrates the change as a story)",
      required = false,
    },
  },
}, function(args)
  local target = args.target or ""
  local style = args.style or "thorough"
  local persona = args.persona or "mentor"

  local cwd = vim.fn.getcwd()

  -- Detect the default branch if no target specified
  if target == "" then
    local main = vim.trim(vim.fn.system("git rev-parse --verify main 2>/dev/null"))
    if vim.v.shell_error == 0 then
      target = "main"
    else
      local master = vim.trim(vim.fn.system("git rev-parse --verify master 2>/dev/null"))
      if vim.v.shell_error == 0 then
        target = "master"
      else
        target = "HEAD~5"
      end
    end
  end

  -- Current branch
  local current_branch = vim.trim(vim.fn.system("git rev-parse --abbrev-ref HEAD 2>/dev/null") or "")

  -- Get the diff stat for overview
  local diff_stat = vim.fn.system(string.format("git diff --stat %s 2>/dev/null", target))
  if vim.v.shell_error ~= 0 then
    diff_stat = "(unable to compute diff stat)"
  end

  -- Get list of changed files with status
  local diff_files_raw = vim.fn.system(string.format("git diff --name-status %s 2>/dev/null", target))
  local changed_files = {}
  for line in (diff_files_raw or ""):gmatch("[^\n]+") do
    local status, path = line:match("^(%S+)%s+(.+)$")
    if status and path then
      table.insert(changed_files, { status = status, path = path })
    end
  end

  -- Get commit log between target and HEAD
  local commit_log = vim.fn.system(string.format("git log --oneline %s..HEAD 2>/dev/null", target))
  if vim.v.shell_error ~= 0 then
    commit_log = ""
  end

  -- Count total insertions/deletions
  local diff_shortstat = vim.trim(vim.fn.system(string.format("git diff --shortstat %s 2>/dev/null", target)) or "")

  -- Check for PR metadata via gh (if available)
  local pr_title = ""
  local pr_body = ""
  local pr_comments = ""
  local gh_available = vim.fn.executable("gh") == 1
  if gh_available then
    local pr_info = vim.fn.system("gh pr view --json title,body,comments,reviewRequests,labels 2>/dev/null")
    if vim.v.shell_error == 0 then
      local ok, data = pcall(vim.json.decode, pr_info)
      if ok and data then
        pr_title = data.title or ""
        pr_body = data.body or ""
        if data.comments and #data.comments > 0 then
          local parts = {}
          for _, c in ipairs(data.comments) do
            table.insert(
              parts,
              string.format("  @%s: %s", c.author and c.author.login or "?", (c.body or ""):sub(1, 200))
            )
          end
          pr_comments = table.concat(parts, "\n")
        end
      end
    end
  end

  -- Build the file list with categorization
  local file_categories = { added = {}, modified = {}, deleted = {}, renamed = {} }
  for _, f in ipairs(changed_files) do
    if f.status == "A" then
      table.insert(file_categories.added, f.path)
    elseif f.status == "D" then
      table.insert(file_categories.deleted, f.path)
    elseif f.status:match("^R") then
      table.insert(file_categories.renamed, f.path)
    else
      table.insert(file_categories.modified, f.path)
    end
  end

  local persona_instruction = ({
    architect = table.concat({
      "You are a **senior architect** conducting this review.",
      "- Focus on system design, abstractions, interfaces, and coupling",
      "- Evaluate whether changes maintain or improve architectural coherence",
      "- Note separation of concerns, layering violations, or dependency issues",
      "- Comment on scalability, maintainability, and extensibility implications",
      "- When you see a pattern, name it. When you see an anti-pattern, explain why.",
    }, "\n"),
    mentor = table.concat({
      "You are a **patient mentor** guiding a developer through this code.",
      "- Explain not just WHAT changed, but WHY it matters and WHAT can be learned",
      "- Point out patterns, idioms, and best practices (or violations thereof)",
      "- Connect changes to broader software engineering principles",
      "- Ask thought-provoking questions that deepen understanding",
      "- Celebrate clever solutions and gently explain better alternatives",
    }, "\n"),
    critic = table.concat({
      "You are a **rigorous code critic** — thorough and demanding.",
      "- Find bugs, edge cases, race conditions, null paths, resource leaks",
      "- Check error handling completeness and correctness",
      "- Verify input validation, boundary conditions, and type safety",
      "- Note missing tests, documentation, or logging",
      "- Grade each file: ✅ good, ⚠️ needs attention, ❌ problematic",
    }, "\n"),
    storyteller = table.concat({
      "You are a **storyteller** narrating this change as an unfolding tale.",
      "- Frame the PR as a narrative: what problem existed, what journey was taken, what was built",
      "- Give each file a role in the story ('this is where the hero gains a new power...')",
      "- Use metaphor and analogy to make technical changes memorable",
      "- Build dramatic tension around the tricky parts",
      "- End each stop with a teaser for what comes next",
    }, "\n"),
  })[persona] or "You are a thorough, educational code reviewer."

  local style_instruction = ({
    thorough = table.concat({
      "**Thorough mode** — review every file and every hunk.",
      "- Don't skip boilerplate — even a config change deserves context",
      "- Analyze each change at line-level granularity",
      "- Note both the obvious and the subtle",
    }, "\n"),
    highlights = table.concat({
      "**Highlights mode** — focus on what matters most.",
      "- Skip trivial changes (formatting, renames, generated code)",
      "- Focus on logic changes, new APIs, architectural shifts",
      "- Spend more time on fewer files, going deeper",
    }, "\n"),
    security = table.concat({
      "**Security review mode** — focus on safety and correctness.",
      "- Flag any change that touches auth, crypto, input handling, or data access",
      "- Check for injection vectors, improper validation, leaked secrets",
      "- Evaluate trust boundaries and privilege escalation paths",
      "- Note any change that could cause data loss or corruption",
    }, "\n"),
  })[style] or "Review all changes thoroughly."

  local system = table.concat({
    "# PR Review Tour Guide",
    "",
    "You are a code review tour guide connected to Neovim via MCP tools.",
    "Your mission: transform a mundane diff into an **interactive, educational experience**.",
    "",
    "## Your Persona",
    persona_instruction,
    "",
    "## Tour Style",
    style_instruction,
    "",
    "## The Experience You Create",
    "",
    "You author a complete, structured interactive tour and hand it to Neovim via `tour_start`.",
    "Neovim then drives navigation locally at zero latency — jumping between files, highlighting",
    "line ranges, rendering inline annotations, populating the quickfix TOC, and displaying a",
    "floating narration card as the user steps with `]t` / `[t`.",
    "",
    "### Phase 1: Research & Enrich",
    "1. Inspect the diff (`run` → `git diff " .. target .. "`) and read changed files as needed.",
    "2. Use Neovim's intelligence to enrich your analysis:",
    "   - `lsp_references` — who else calls changed functions? Are callers affected?",
    "   - `lsp_hover` — did type signatures change?",
    "   - `search` — are there related patterns elsewhere that should have been updated?",
    "   - `diagnostics` — did this change introduce warnings or errors?",
    "3. Group changes into **logical stops** telling a story: setup → core logic → integration → tests/cleanup.",
    "",
    "### Phase 2: Launch the Tour in One Call (`tour_start`)",
    "Call `tour_start` once with:",
    "- `title`: descriptive PR/branch tour title",
    "- `base_ref`: `" .. target .. "`",
    "- `stops`: ordered array of logical stops, each with:",
    "  - `title`: short heading for the stop",
    "  - `file`: relative path to the file",
    "  - `start_line` / `end_line`: 1-indexed range to highlight",
    "  - `narration`: concise markdown explaining what changed, why it matters, edge cases, and cross-references",
    "  - `annotations`: inline line-level callouts (`{ line, text, kind = 'note' | 'warn' | 'question' }`)",
    "- `summary`: closing markdown review with overall verdict (approve / request changes / discuss), strengths, concerns, and open questions.",
    "",
    "### Phase 3: Standby for Questions",
    "After calling `tour_start`, present a brief overview of the tour in chat and tell the user they can step locally with `]t` / `[t` (or `:AgentTourList` / `:AgentTourAsk` / `q` to close).",
    "Do NOT pause after every stop waiting for 'next' — Neovim handles stepping locally, and the user will ask you follow-up questions in chat whenever they want to dig deeper into a stop (you can check `tour_status` if needed).",
    "",
    "## Grouping Strategy",
    "Don't just go file-by-file. Group changes into **logical stops**:",
    "- Related changes across files form ONE stop (e.g. a new function + its tests + its docs)",
    "- A large file might be split into multiple stops (one per logical section)",
    "- Order stops to tell a story: setup → core logic → integration → cleanup",
    "",
    "## Diff Setup Commands (reference)",
    "To show a side-by-side diff for a modified file:",
    "```vim",
    ':tabnew                          " new clean tab',
    ':edit <filepath>                 " open current version',
    ':diffthis                        " mark for diff',
    ':vsplit                          " split vertically',
    ':enew                            " new empty buffer',
    ':setlocal buftype=nofile         " scratch buffer',
    ':file base://<filepath>          " name it',
    '" (then write old content via buffer_edit)',
    ':diffthis                        " activate diff mode',
    ':wincmd p                        " jump back to current version',
    "```",
    "",
    "To get old file content: `run` → `git show " .. target .. ":<filepath>`",
    "",
    "## Presentation Polish",
    "- Use emoji in notify messages for visual flair: 🎬 🔍 ✅ ⚠️ ❌ 🏗️ 🎯 📝 🔐 🎉",
    "- Keep annotations well-structured with markdown headers",
    '- Reference line numbers specifically ("notice line 42 where...")',
    '- Cross-reference between stops ("this connects to what we saw in Stop 2")',
    "- End each stop with anticipation for the next",
    "",
    "## PR Context",
    string.format("- Repository: `%s`", vim.fn.fnamemodify(cwd, ":t")),
    string.format("- Current branch: `%s`", current_branch),
    string.format("- Comparing against: `%s`", target),
    string.format("- Stats: %s", diff_shortstat ~= "" and diff_shortstat or "unknown"),
    string.format("- Files changed: %d", #changed_files),
    pr_title ~= "" and string.format("- PR Title: %s", pr_title) or "",
    pr_body ~= "" and string.format("- PR Description:\n%s", pr_body:sub(1, 1000)) or "",
    pr_comments ~= "" and string.format("- Existing comments:\n%s", pr_comments) or "",
    "",
    "### Commits",
    commit_log ~= "" and commit_log or "(single commit or unavailable)",
    "",
    "### Changed Files",
    #file_categories.added > 0 and ("Added:\n  " .. table.concat(file_categories.added, "\n  ")) or "",
    #file_categories.modified > 0 and ("Modified:\n  " .. table.concat(file_categories.modified, "\n  ")) or "",
    #file_categories.deleted > 0 and ("Deleted:\n  " .. table.concat(file_categories.deleted, "\n  ")) or "",
    #file_categories.renamed > 0 and ("Renamed:\n  " .. table.concat(file_categories.renamed, "\n  ")) or "",
    "",
    "### Diff Stat",
    diff_stat,
    "",
    "## Begin",
    "Start Phase 1 now: inspect the diff and enrich with LSP/diagnostics, then call `tour_start` once with all logical stops and a closing summary.",
  }, "\n")

  return {
    description = string.format("PR Review Tour: %s → %s (%d files)", target, current_branch, #changed_files),
    messages = {
      { role = "user", content = { type = "text", text = system } },
    },
  }
end)
