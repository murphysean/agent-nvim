# agent-nvim

<p align="center">
  <a href="https://github.com/murphysean/agent-nvim"><img src="https://img.shields.io/badge/github-murphysean/agent--nvim-181717?style=flat&logo=github" alt="GitHub"></a>
  <a href="https://github.com/neovim/neovim/releases/tag/stable"><img src="https://img.shields.io/badge/Neovim-0.11-90E59A?style=flat&logo=neovim&logoColor=white" alt="Neovim"></a>
  <a href="https://github.com/murphysean/agent-nvim/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue?style=flat" alt="License"></a>
  <a href="https://github.com/murphysean/agent-nvim/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/murphysean/agent-nvim/ci.yml?style=flat&logo=githubactions&label=stylua" alt="CI"></a>
</p>

A Neovim plugin that exposes a local MCP (Model Context Protocol) server over Streamable HTTP. External AI agents — Claude Code, Goose, Kiro CLI — connect to your running Neovim instance and get an LLM-friendly API to list directories, search files, read with line numbers, and edit with inline diffs that you review and accept before they're applied. Also exposes LSP, diagnostics, quickfix, terminals, and full Ex command access.

When a connected client supports **sampling**, the plugin activates AI-powered features directly in the editor: code completion, explain, fix, refactor, and review — all driven by the connected agent's LLM through MCP's `sampling/createMessage` protocol.

## Requirements

- **Neovim** ≥ 0.11

## Why

Instead of embedding an LLM inside Neovim, let external agents drive your editor. You stay in your terminal running Claude Code and say "find all usages of `AuthMiddleware` and put them in my quickfix list" — the agent researches it, then pushes the results into your Neovim session for you to navigate with `:cnext` / `:cprev`.

With sampling support, the flow also works in reverse: you press `<leader>ac` in the editor, and the plugin sends a completion request *through* the connected agent's LLM — giving you AI-assisted coding without leaving Neovim or configuring a separate API key.

## Install

### lazy.nvim

```lua
{
  "murphysean/agent-nvim",
  lazy = false,
  config = function()
    require("agent-nvim").setup({
      host = "127.0.0.1",
      port = 3000,
      auto_start = true,
    })
  end,
}
```

### Local development (lazy.nvim)

```lua
{
  dir = "~/path/to/agent-nvim",
  name = "agent-nvim",
  lazy = false,
  config = function()
    require("agent-nvim").setup()
  end,
}
```

### packer.nvim

```lua
use {
  "murphysean/agent-nvim",
  config = function()
    require("agent-nvim").setup()
  end,
}
```

## Configuration

```lua
require("agent-nvim").setup({
  host = "127.0.0.1",           -- Listen address
  port = 0,                     -- 0 = kernel picks a free port (per-instance isolation)
  auto_start = true,            -- Start server when Neovim launches
  allow_code_execution = true,  -- Enable lua_exec, nvim_exec, nvim_eval, run (set false to disable)
  review_edits = true,          -- Show diff review UI before applying edit_file/write_file
  review_new_files = false,     -- Also prompt before creating brand-new files
  review_via_client = false,    -- 2026-07-28: also ask elicitation-capable clients to approve edits over MRTR (default: in-buffer review)
  log_level = "info",           -- Event broadcast level: "debug", "info", "warning", "error"
  protocol_2026 = true,         -- Serve the stateless 2026-07-28 era too (set false for handshake-only legacy)
  code_review = {
    default_base = nil,         -- nil = origin/HEAD, then main/master
    tour = "ask",               -- "ask" | "always" | "never"
    offer_chat = true,          -- Offer a contextual follow-up chat
  },
})
```

By default `port = 0` lets the OS pick a free port so multiple Neovim
instances don't collide. Discover the URL for the current instance with
`:McpStatus`, copy it with `:McpUrl!`, or read the per-instance lockfile at
`$XDG_RUNTIME_DIR/agent-nvim/<pid>.json` (falls back to `stdpath('state')`).
Set `port = 3000` for a fixed port if you need a stable URL for legacy
single-instance setups.

Run `:checkhealth agent-nvim` to verify the install: it reports the active
protocol eras, whether the server is up, connected sessions and subscriptions,
edit-review mode, AI-assist availability, the ACP agent, and active chats.

## Commands

### MCP server

| Command            | Description                              |
|--------------------|------------------------------------------|
| `:McpStart`        | Start the MCP server                     |
| `:McpStop`         | Stop the MCP server                      |
| `:McpStatus`       | Show server status and session count     |
| `:McpUrl`          | Print the MCP server URL (`:McpUrl!` copies to clipboard) |
| `:McpSample`       | Send a sampling/createMessage request    |

### Sampling / AI assist

| Command            | Description                              |
|--------------------|------------------------------------------|
| `:McpAutoComplete [hint]` | AI code completion at cursor (normal/visual) |
| `:McpGenSnippets [filetype]` | Generate project-local LuaSnip snippets for a filetype |

### Edit review

See [Edit review](#edit-review) below.

| Command            | Description                              |
|--------------------|------------------------------------------|
| `:McpReviewAccept` | Accept the pending edit in the review buffer |
| `:McpReviewAcceptAll` | Accept now and auto-accept future edits this session |
| `:McpReviewReject [reason]` | Reject the pending edit, optionally with a reason for the agent |
| `:McpReviewFocus`  | Focus the edit-review window             |

### ACP chat

| Command            | Description                              |
|--------------------|------------------------------------------|
| `:AcpChat`         | Open the ACP chat window                 |
| `:AcpChatToggle`   | Toggle chat window (session stays alive) |
| `:AcpChatNew`      | Start a new chat session                 |
| `:AcpChatNext`     | Switch to next chat session              |
| `:AcpChatPrev`     | Switch to previous chat session          |
| `:AcpChatSwitch`   | Switch to a specific chat session by ID (`<id>`) |
| `:AcpChatList`     | List active chat sessions                |
| `:AcpChatSend`     | Send or queue a prompt in the active session |
| `:AcpChatSteer`    | Interrupt the in-flight turn and steer immediately |
| `:AcpChatCancel`   | Cancel the in-flight agent turn          |
| `:AcpChatContext`  | Preview the live Neovim context sent with each chat turn     |
| `:AcpChatClose`    | Close the active chat session            |

### Code tours

See [Code tours](#code-tours) below. Most of these act on the currently active tour.

| Command            | Description                              |
|--------------------|------------------------------------------|
| `:AgentTourNext`   | Jump to the next tour stop (same as `]t`) |
| `:AgentTourPrev`   | Jump to the previous tour stop (`[t`)    |
| `:AgentTourGoto`   | Jump to a 1-based stop number (`<n>`)    |
| `:AgentTourList`   | List stops; pick one to jump to          |
| `:AgentTourToggle` | Toggle the tour card's visibility        |
| `:AgentTourFocus`  | Focus the tour card window               |
| `:AgentTourAsk`    | Ask the chat agent about the current stop (`[question]`) |
| `:AgentTourSave`   | Save the active tour to a JSON file (`[file]`, defaults to `./agent-tour.json`) |
| `:AgentTourLoad`   | Load and start a saved JSON tour (`<file>`) |
| `:AgentTourClose`  | Close the tour                           |

### Branch review

| Command            | Description                              |
|--------------------|------------------------------------------|
| `:AgentReviewBranch [base]` | Review committed branch changes against a base and open an editable Markdown review |
| `:AgentReviewTour [base]` | Compatibility alias: review the branch and start the tour automatically |
| `:AgentReviewChat` | Open a follow-up chat seeded with the current review/tour context |

### Verification helpers

These spawn real agent processes; they exist for development and
troubleshooting rather than daily use.

| Command            | Description                              |
|--------------------|------------------------------------------|
| `:McpAcpTest`      | Spawn `goose acp --no-builtins` and run one prompt end-to-end (verification) |
| `:McpBridgeTest`   | Verify the stdio bridge round-trip (initialize handshake) without a live agent |

## AI Assist (Sampling)

When a connected client supports `sampling/createMessage`, the plugin dynamically activates AI-powered keybindings. These are **only available** when a capable client is connected — they disappear when the client disconnects.

| Keybind | Mode | Action |
|---------|------|--------|
| `<leader>ac` | n, v | **Code completion** — generates code at cursor or replaces selection |
| `<leader>ae` | n, v | **Explain** — explains the selection or function in a new tab |
| `<leader>af` | n, v | **Fix** — repairs diagnostics (errors/warnings) in the buffer |
| `<leader>ar` | n, v | **Refactor** — prompts for instructions, then rewrites the selection |
| `<leader>av` | n, v | **Review** — opens a code review in a new scratch tab |
| `<leader>as` | n | **Snippets** — generates project-local LuaSnip snippets for the current filetype |

### How it works

1. Each command gathers rich context: cursor position, surrounding code, LSP symbols, treesitter scope, diagnostics, imports, git diff
2. A prompt template (`prompts/templates/*.md`) is rendered with the context
3. The rendered prompt is sent to the connected client via `sampling/createMessage`
4. The client's LLM generates a response
5. The response is applied: inserted (complete), shown in a tab (explain/review), or applied to the buffer (fix/refactor)

### Project snippets (`:McpGenSnippets`)

`:McpGenSnippets [filetype]` (also `<leader>as`) teaches the agent your
project's own idioms and writes LuaSnip snippets for a filetype:

1. Samples up to three representative files of that filetype (source directories
   such as `lua/`, `src/`, `lib/` are preferred over tests/docs, and generated
   files are skipped), plus the existing snippet file and the top-level layout
2. The agent returns a LuaSnip `from_lua` table of plain snippets — no `require`,
   no `fmt()`, one string per body line
3. The response is syntax-checked and evaluated in a restricted environment
   (`io`, `os`, `require`, and `vim` are unavailable), so a bad response cannot
   run code just by being validated
4. The result is written to `<project>/.luasnippets/<filetype>.lua`. If that file
   already exists you get a side-by-side diff and must confirm, so re-running
   refines the file instead of blindly overwriting it
5. LuaSnip is reloaded automatically when it is installed

Point LuaSnip's Lua loader at the project directory once:

```lua
require("luasnip.loaders.from_lua").lazy_load({ paths = { "./.luasnippets" } })
```

Unlike the keybind, `:McpGenSnippets` also works with the ACP backend: it uses a
sampling-capable client when one is connected, otherwise `acp.command`.

### Edit review

`edit_file` and `write_file` never write silently. Unless `review_edits =
false`, each proposed change opens as a diff in a scratch buffer for you to
decide:

| Key | Action |
|-----|--------|
| `a` | Accept the edit |
| `A` | Accept and auto-accept all remaining edits this session |
| `r` | Reject the edit |
| `R` | Reject with a reason — the reason is sent back to the agent |
| `e` | Edit the proposed text inline before applying |

`:McpReviewAccept`, `:McpReviewAcceptAll`, `:McpReviewReject [reason]`, and
`:McpReviewFocus` do the same from the command line.

- `review_new_files = true` additionally gates `write_file` creation of new
  files; by default only edits to existing files are reviewed (overwriting a
  brand-new file has nothing to diff against).
- Multiple pending edits are queued — the review buffer footer shows how many
  are waiting (`+N queued`) and each is reviewed in turn. Rejections are
  reported back to the agent, which can adjust rather than blindly retry.
- For 2026-07-28 clients that declare `elicitation`, `review_via_client = true`
  routes the decision through MRTR (`elicitation/create`) instead of the
  in-buffer UI. All other clients — and everything by default — keep the
  in-buffer review. Note the in-buffer review also works while an agent is
  blocked waiting on the edit.

### Branch review (`:AgentReviewBranch`)

`<leader>ab` (or `:AgentReviewBranch [base]`) reviews the current branch's
**committed** changes against a base branch. The scope is resolved
deterministically in Neovim, not inferred by the agent:

1. Resolve the base (explicit argument, `code_review.default_base`,
   `origin/HEAD`, `origin/main`, `main`, `origin/master`, or `master`).
2. Compute `git merge-base <base> HEAD` and review exactly
   `git diff <merge-base> <head>`.
3. Exclude working-tree edits and commits that exist only on the base branch.

The agent researches the change and returns a complete Markdown review, which
opens in an editable scratch buffer named `agent-review://<branch>-<id>.md`.
The buffer is never written automatically; use `:w path` to save it, or keep
working from it. Once the review is ready, Neovim can offer:

- **Start interactive tour** — asks the same agent session to call
  `tour_start` with the review's findings and the resolved `review_id`.
- **Open follow-up chat** — focuses the originating chat, or creates a new one
  seeded with the exact scope, current review Markdown, and tour stops.
- **Not now** — leave the review buffer open.

`code_review.tour` controls the tour offer: `"ask"` (default), `"always"`
(skip the menu and request the tour), or `"never"` (no tour action).
`code_review.offer_chat = false` hides the follow-up chat offer.

`:AgentReviewTour [base]` is the compatibility alias for the old command and
starts with `tour = "always"`. `:AgentReviewChat` opens a contextual chat for
the review in the current buffer, the active tour, or the latest review.
Chats can ask for tours at any time; all tours use the same `tour_start`
engine.

### Code tours

A tour is an interactive, zero-latency code walkthrough: the agent authors
all stops in one `tour_start` call, and Neovim handles the rest — jumping
between files, highlighting line ranges, populating the quickfix list, and
rendering a floating narration card. Navigation happens locally, with no LLM
round-trip per stop.

Agents normally start tours themselves (e.g. after a review), but you can
drive everything from the keyboard:

| Key / Command | Action |
|---------------|--------|
| `]t` / `[t` | Next / previous stop (global; the previous bindings are restored on close) |
| `n` / `p` | Next / previous stop (inside the tour card) |
| `l` | List stops and pick one |
| `?` | Ask the chat agent about the current stop |
| `q` | Close the tour |
| `<Esc>` | Return focus to the code window |
| `:AgentTourNext` / `:AgentTourPrev` | Next / previous stop |
| `:AgentTourGoto {n}` | Jump to stop number `n` |
| `:AgentTourList` | List stops |
| `:AgentTourToggle` / `:AgentTourFocus` | Hide/show or focus the card |
| `:AgentTourAsk [question]` | Ask about the current stop from the chat |
| `:AgentTourSave [file]` / `:AgentTourLoad <file>` | Persist / restore a tour as JSON (`save` defaults to `./agent-tour.json`) |
| `:AgentTourClose` | Close the tour |

Tours started from a branch review are linked to its review record
(`review_id`), so `:AgentTourAsk` and `:AgentReviewChat` can seed the chat
with the full review context. `:AgentTourSave` / `:AgentTourLoad` round-trip
the `review_id` as well.

Agent-facing tools: `tour_start`, `tour_status`, `tour_close`.

### blink.cmp Integration

If [blink.cmp](https://github.com/saghen/blink.cmp) is installed, the plugin **automatically registers** as a completion source — no configuration needed. Type a few characters and "✨ AI Complete" appears in your completion menu. Accept it to trigger AI completion.

Trigger keywords: `ai`, `llm`, `gen`, `complete`, `autocomplete`, `fillmein`, `helpme`

### completefunc/omnifunc Fallback

For users without blink.cmp, the plugin claims `completefunc` and/or `omnifunc` on buffers where they're unclaimed:

- `<C-x><C-u>` — triggers AI completion via completefunc
- `<C-x><C-o>` — triggers AI completion via omnifunc (only if no LSP is attached)

These are claimed dynamically per-buffer and released when the client disconnects.

## ACP Chat

The plugin includes a built-in chat UI powered by the [Agent Client Protocol](https://agentclientprotocol.com/) (ACP). It spawns an agent (default: `goose acp --no-builtins`) and gives it access back to your Neovim instance via the MCP HTTP server. `--no-builtins` is forced on every goose spawn the plugin makes, so the agent's only tool surface is the nvim tools exposed through the MCP bridge — goose's built-in developer/shell/editor extensions are not loaded. (Requires goose with the `--no-builtins` flag, e.g. goose 1.63.0+. If you want specific builtins alongside the nvim tools, pass them explicitly, e.g. `args = { "acp", "--with-builtin", "developer" }` — `--no-builtins` is added for you and composes with `--with-builtin`.)

Open with `:AcpChat` or `<leader>aa`. Toggle with `<A-a>` (normal or terminal mode, so it works from the composer; set `chat.toggle_key`) or `<leader>at`.

### Chat Architecture & Keybindings

Opening `:AcpChat` (`<leader>aa`) splits the code window and gives the chat its own column (`chat.layout = "split"`, the default):

1. **Read-Only Transcript Window (`ai-chat-1.md`)**: Split off the code window (to the right by default; see `chat.split`). Its winbar holds a tab for each chat plus a `+` tab; click a tab to switch chats, or `+` to start one. Transcript buffers stay out of `:ls` and NvChad's `tabufline`, so your code tabs and chat tabs are separate. Set `chat.listed = true` to combine them. `modifiable = false` prevents accidental edits or undo corruption while streaming, while allowing normal visual selection/yanking and file/symbol jumps. Jumps (`<CR>`, `gf`, `gd`) open the file in the code window and leave the chat in place.
2. **Terminal Input Composer**: At the bottom of the chat column. Because input runs in a dedicated terminal buffer, you can type your next prompt while the LLM is actively responding, queue multiple follow-ups, or steer the agent mid-turn.

`chat.layout = "main"` restores the previous layout: the transcript is a listed buffer in the main code window (a normal tab in `tabufline`), and the composer reuses NvChad's bottom terminal slot (`nvchad.term` `"bo sp"`, falling back to a `botright` split).

#### Transcript Buffer Keybindings (`n` mode)

| Key | Action |
|-----|--------|
| `<CR>` | Jump to file (`path:line:col`, markdown link, or tool card) or function/symbol under cursor (`<C-o>` returns to chat) |
| `gf` / `gF` | Jump to file (`path:line:col`) under cursor |
| `gd` | Jump to function/method/type definition under cursor (via LSP `workspace/symbol` + workspace definition fallback) |
| `za` / `zo` / `zc` | Toggle / open / close the full tool output (or diff) for the tool result under cursor |
| `zR` / `zM` | Expand / collapse all tool outputs in the transcript |
| `i` / `a` | Focus the terminal prompt composer in Terminal mode |
| `]b` / `[b` | Jump to next / previous block (message, tool card, status) |
| `q` | Hide the chat (closes the chat column; sessions stay alive and `:AcpChat` brings them back) |
| `<C-c>` | Cancel the in-flight agent turn |

#### Terminal Composer Controls (`t` mode)

| Key / Command | Action |
|---------------|--------|
| `Enter` | **Send** prompt when idle, or **Queue** follow-up prompt while the agent is streaming |
| `Ctrl-G` | **Steer immediately** — interrupts the in-flight turn (`session/cancel`) and immediately sends your steering prompt ahead of any queued prompts |
| `Ctrl-J` / `Alt-Enter` / `\`+`Enter` | Insert a literal newline (multi-line pastes also stay unsubmitted until `Enter`) |
| `Up` / `Down` | Recall previous prompts from history |
| `Ctrl-C` | Clear current draft if non-empty, otherwise cancel the in-flight turn |
| `<C-w>k` / `h` / `l` | Jump directly to adjacent editor/transcript windows from Terminal mode |
| `/steer <msg>` (`/s`) | Interrupt current turn and steer immediately |
| `/queue <msg>` (`/q`) | Queue a prompt to run after the current turn |
| `/cancel` (`/stop`) | Cancel the in-flight turn |
| `/pop` | Pop the most recently queued prompt back into the composer for editing |
| `/resume` | Resume a paused queue (after a manual cancel) |
| `/clear-queue` (`/clearq`) | Clear all queued prompts |
| `/new` / `/next` / `/prev` | Create or cycle chat sessions |
| `/thinking` | Toggle agent reasoning visibility |
| `/context [on\|off\|toggle]` | Toggle live editor-context injection for the active chat |
| `/exit` (`/hide`, `/quit`) | Hide the chat (the session stays alive) |
| `/close` | Close the active chat session |
| `/help` (`/h`, `/?`) | Show composer shortcuts |

### Chat UI Layout

```
┌──────────────────────────────────────────────────────────────────────────┐
│  [src/main.rs]  [src/lib.rs]                         ← buffer tabs       │
├─────────────────────────────────┬────────────────────────────────────────┤
│                                 │  chat 1   chat 2   +    ← chat tabs    │
│ fn parse_header(buf: &[u8])     ├────────────────────────────────────────┤
│     -> Result<Header> {         │ # AI Chat #1                           │
│   ...                           │   session ready (id=abc123)            │
│                                 │ │ you:                                 │
│                                 │ │ Fix the error in src/main.rs         │
│                                 │   ▸ read_file (path: src/main.rs)      │
│                                 │   ◂ read_file (result: 1-42 of 42)     │
│                                 │   Fixed the type mismatch in           │
│                                 │   `parse_header` at src/main.rs:42:5.  │
│                                 │   [queued #1] Now run cargo test       │
│                                 ├────────────────────────────────────────┤
│                                 │ [chat 1 · streaming · 1 queued] >      │
└─────────────────────────────────┴────────────────────────────────────────┘
```

#### Tool call output

Each batch of tool calls renders as a ruled card, with `▸` marking calls going
out to a tool and `◂` marking results coming back. This mirrors goose CLI:

```
─────────────────────────────────────────────────────────
  ▸ read_file (path: src/main.rs, lines: 12-40)
  ▸ run (command: cargo test)
  ◂ run (result: exit_code: 0, stdout: test result: ok.)
    test result: ok. 412 passed
    running 412 tests
    … (3 more lines)
  ◂ read_file (result: File: src/main.rs (562 lines total))
    File: src/main.rs (562 lines total)
      12	fn main() {
    … (2 more lines)
─────────────────────────────────────────────────────────
```

Calls issued together share one card — they are one batch of the agent's loop —
and their results append inside it as they arrive, so a batch completing out of
order still reads correctly. The closing rule is drawn once every call in the
batch has reported, which marks the block's full extent.

Each result shows a one-line summary plus a few preview lines of the body.
Arguments are summarized onto a single line, preferring the key that identifies
what the call touches (`path`, `command`, `query`, …) and skipping source-text
arguments like `old_string`/`new_string`. Summaries and previews are clipped to
the window's text width, so no line ever wraps. Failures render as
`◂ tool (failed: <message>)`.

```lua
require("agent-nvim").setup({
  chat = {
    tool_cards = true,        -- ruled cards with ▸ / ◂ arrows
    tool_preview_lines = 3,   -- result lines shown before eliding
    card_arrows = true,       -- show the ▸ / ◂ direction arrows
  },
})
```

Set `tool_cards = false` for plain `Tool Call:` / `Tool Result:` lines.

#### Layout, cards and separators

The transcript is built from **fixed-width, indented rules**. They are a
constant 40 characters (indented by 2), not sized to the window, so resizing
Neovim never leaves mismatched or wrapped rules behind.

```
  ────────────────────────────────────────
│ you:
│ Introduce yourself, then list the lua files.
I'm goose, an open-source AI agent by AAIF — let me look at that directory.
  ────────────────────────────────────────
  ▸ shell (command: ls -la lua/agent-nvim/chat/)
  ◂ shell (result: total 8)
    total 8
    … (4 more lines)
  ────────────────────────────────────────
Here's what's there:
  ────────────────────────────────────────
[turn end: end_turn]
  ────────────────────────────────────────
```

Rules mark the edges of each block:

- **Your prompt** opens a card, marked with a `│` gutter bar so it never reads
  as a continuation of the agent's prose. The bar is at a fixed column, so it
  survives a resize.
- **Each tool batch** gets its own card, opened when the batch starts and closed
  once every call in it has reported.
- **The turn** closes with a rule after the turn-end status line.

The turn's reasoning and message sit between the prompt's card and the first
tool card — which is why the agent's reply reads as belonging to your message.

With `tool_cards = false` there are no tool cards, so a rule is instead drawn at
each agent-loop step (a new assistant `messageId`), keeping the steps visible.

```lua
require("agent-nvim").setup({
  chat = {
    rule_width = 40,       -- rule length, in characters
    rule_indent = 2,       -- columns of indent before each rule
    rule_char = "─",       -- rule character, or "" to disable rules
    prompt_gutter = "│",   -- gutter bar on your prompt, or "" to disable
  },
})
```

#### Line categories

Each kind of line gets its own highlight group, so the transcript is scannable
at a glance. The groups are *linked* to standard ones, so they follow your
colorscheme; define any of them yourself to override (yours wins):

| Content | Group | Linked to |
|---|---|---|
| Status / meta (`spawning agent…`, `session ready`, `[turn end: …]`) | `AgentNvimMeta` | `Comment` |
| Your prompt | `AgentNvimUser` | `Title` |
| `Tool Call:` lines | `AgentNvimToolCall` | `Function` |
| `Tool Result:` lines | `AgentNvimToolResult` | `Comment` |
| Failed tool results | `AgentNvimToolError` | `DiagnosticError` |
| Step separator rule | `AgentNvimSeparator` | `NonText` |

```lua
-- e.g. make your own prompt stand out
vim.api.nvim_set_hl(0, "AgentNvimUser", { link = "DiagnosticInfo", bold = true })
```

#### Streaming

Agent text is written to the buffer raw as chunks arrive; markdown is applied
*on top* of that text via extmarks, which is what lets the highlighting be
recomputed in place without touching the underlying text.

By default the message is re-highlighted as it streams (throttled to ~120ms).
Set `live_markdown = false` to leave the text raw while it arrives and apply
markdown once, when the message is complete — calmer for long answers, at the
cost of showing raw `**` and `` ` `` markers until it finishes.

### Configuration

```lua
require("agent-nvim").setup({
  acp = {
    command = "goose",
    -- --no-builtins is enforced on every goose spawn: the agent gets ONLY the
    -- nvim tools via the MCP bridge (no developer/editor/shell builtins).
    -- You don't need to spell it out — it is injected even if you pass
    -- args = { "acp" } yourself.
    args = { "acp", "--no-builtins" },
    -- Environment merged over the inherited environment for the spawned
    -- goose. Use this to pick the provider/model without touching your
    -- global goose config, e.g.:
    --   env = { GOOSE_PROVIDER = "ollama_cloud", GOOSE_MODEL = "glm-5.1" },
    env = {},
    -- ACP session mode to select after the session is created (optional).
    -- Kiro CLI lists its agent profiles as modes; see "Kiro CLI as the chat
    -- agent" below.
    -- mode = "nvim",
    -- System prompt guidance for chat sessions. mode: "append" (default —
    -- layer on top of the agent's own prompt) | "set" (replace) | "off".
    -- `extra` adds your own instructions (string or function returning one).
    system_prompt = {
      mode = "append",        -- "append" | "set" | "off"
      extra = nil,            -- e.g. "Prefer the nvim tools over shell for file work."
    },
    -- Live Neovim context snapshot (active buffer, cursor, Treesitter scope,
    -- LSP outline, open buffers, diagnostics) injected under a keyed slot
    -- before each turn. /context in the composer toggles it per chat.
    live_context = {
      enabled = true,
      max_buffers = 15,
      max_diagnostics = 10,
      max_symbols = 25,
      include_lsp = true,
      include_treesitter = true,
    },
  },
  chat_input_height = 6, -- height of the bottom terminal composer split (fallback when nvchad.term is absent)
  tools = {
    buflisted = true,       -- list auto-opened buffers in bufferline / :ls
    dedicated_tab = false,  -- open agent file splits in a separate tab when no code window exists
    read_limit = 100,       -- default lines returned by read_file / buffer_get_content
    list_limit = 100,       -- default entries returned by list_files
    search_limit = 50,      -- default matches for search, diagnostics, references, symbols, keymaps
    exec_max_lines = 80,    -- default head+tail line cap for run / nvim_exec / eval
    max_line_chars = 160,   -- max chars per preview/match line unless verbose=true
    hover_max_lines = 40,   -- default max lines for lsp_hover unless verbose=true
  },
  chat = {
    layout = "split",       -- "split": own column beside the code window, with chat tabs; "main": in the code window
    split = { position = "right", size = 0.4 }, -- split side (right|left|below|above) and size (fraction or columns/rows)
    listed = nil,           -- list transcripts in :ls / tabufline (nil = only for layout = "main")
    toggle_key = "<A-a>",   -- normal + terminal mode chat toggle; false disables
    show_thinking = false,  -- render agent reasoning
    markdown = true,        -- treesitter highlighting for agent messages
    live_markdown = true,   -- re-highlight while streaming
    emoji = false,          -- prefix lines with icons
    -- Render each tool call as "Tool Call:" / "Tool Result:" lines instead of
    -- single rewritten lines (default true; see tool_cards for the card layout)
    tool_output = true,
    tool_cards = true,        -- ruled cards with ▸ / ◂ arrows per batch
    tool_preview_lines = 3,   -- preview lines shown when fold_tool_output = false
    fold_tool_output = true,  -- collapse tool results to 1 line by default (za/zR/zM to expand)
    card_arrows = true,     -- show the ▸ / ◂ direction arrows
    step_separator = "─",   -- rule between agent-loop steps (only shown with tool_cards = false)
    rule_width = 40,        -- rule length, in characters
    rule_indent = 2,        -- indent before each rule
    rule_char = "─",        -- rule character, or "" to disable rules
    prompt_gutter = "│",    -- gutter bar on your prompt, or "" to disable
  },
})
```

Set `acp = nil` to disable chat entirely.

### Kiro CLI as the chat agent

`kiro-cli acp` works as the chat agent. Kiro does not accept an appended
system prompt over ACP, and the `--no-builtins` flag is goose-only. Instead,
Kiro's v3 engine lists each agent profile as an ACP session mode, and
`acp.mode` selects one when the chat session starts. A profile that allows
only the agent-nvim tools and carries the Neovim guidance as its prompt gives
the same result as goose with `--no-builtins`:

```jsonc
// ~/.kiro/agents/nvim.json
{
  "name": "nvim",
  "description": "Neovim-only agent for agent-nvim ACP chat",
  "prompt": "You are operating inside a live Neovim editor via the agent-nvim MCP server. Use only the agent-nvim tools ...",
  "tools": ["@agent-nvim"],
  "includeMcpJson": false
}
```

```lua
acp = { command = "kiro-cli", args = { "acp" }, mode = "nvim" },
```

Keep the profile in `~/.kiro/agents/` (not a project's `.kiro/agents/`) so it
is found from any working directory. If the mode is not offered, the chat shows
a warning and continues in Kiro's default agent. To skip the per-tool approval
prompts for the Neovim tools, add an MCP rule to
`~/.kiro/settings/permissions.yaml`:

```yaml
rules:
  - capability: mcp
    match: ["agent-nvim/*"]
    exclude: ["agent-nvim/run", "agent-nvim/nvim_exec", "agent-nvim/nvim_eval", "agent-nvim/lua_exec", "agent-nvim/terminal_send"]
    effect: allow
```

## Connecting Clients

### Claude Code

```bash
claude mcp add --transport http neovim http://127.0.0.1:3000/mcp
```

Or add to `.claude/settings.json`:

```json
{
  "mcpServers": {
    "neovim": {
      "type": "url",
      "url": "http://127.0.0.1:3000/mcp"
    }
  }
}
```

**Verify it's connected:**

```bash
claude mcp list
```

You should see `neovim` with status "connected" and all 48 tools listed.

### Kiro CLI

Add to your Kiro MCP configuration (`~/.kiro/settings.json` or project-level):

```json
{
  "mcpServers": {
    "neovim": {
      "type": "url",
      "url": "http://127.0.0.1:3000/mcp"
    }
  }
}
```

Or use the CLI:

```bash
kiro mcp add neovim --url http://127.0.0.1:3000/mcp
```

### Goose

Add to `~/.config/goose/config.yaml`:

```yaml
extensions:
  neovim:
    type: streamable_http
    uri: http://127.0.0.1:3000/mcp
```

Or via CLI:

```bash
goose configure
# Select "Add Extension" → "Streamable HTTP" → url: http://127.0.0.1:3000/mcp
```

### Any MCP Client

- **Endpoint:** `http://127.0.0.1:3000/mcp`
- **Transport:** Streamable HTTP (POST for JSON-RPC, GET for SSE notifications)
- **Protocol versions:** dual-era — `2026-07-28` (stateless) plus `2025-11-25`, `2025-06-18`, `2025-03-26` (initialize handshake)
- **No authentication required** (localhost only)

Dual-era dispatch: a request whose `params._meta` carries
`io.modelcontextprotocol/protocolVersion` is served statelessly under
`2026-07-28` — no session, no `Mcp-Session-Id`, `server/discover`, `resultType`
on every result, `ttlMs`/`cacheScope` on cacheable results, and
`MCP-Protocol-Version`/`Mcp-Method`/`Mcp-Name` headers validated against the
body. An `initialize` request selects the legacy lifecycle and negotiates
within the 2025 revisions, echoing the client's version when supported and
answering `2025-11-25` otherwise. Disable the modern era with
`protocol_2026 = false` if you only want the handshake-based behaviour.

Multi Round-Trip Requests (MRTR) are how a modern request asks the client for
something only it can provide. A tool call that needs a user decision — the
edit review — answers `resultType: "input_required"` with an `inputRequests`
map plus an opaque `requestState`; the client prompts its own user and retries
the same call with `inputResponses` and that state, and the call completes.
Nothing is stored server-side between the two requests. `requestState` is
HMAC-signed with a per-process key and bound to the originating method, target
name and a digest of the request parameters; it expires after 15 minutes and
can be used once. Requests the client did not declare are never sent: only a
peer advertising `elicitation` is asked to approve an edit, so agents without
it (and all legacy clients) keep the in-buffer keymaps. Sampling, roots, and
`ping` are deprecated for 2026-07-28 clients (SEP-2577) — sampling reaches them
only as an `inputRequests` entry of a request they made, never as an
unsolicited server request.

Change notifications for modern clients ride `subscriptions/listen`: the reply
to that request *is* the stream. The server acknowledges the requested filter
first (`notifications/subscriptions/acknowledged`), then tags every message
with `_meta["io.modelcontextprotocol/subscriptionId"]` = the listen request's
id, honours only the filter fields the client asked for
(`toolsListChanged`, `promptsListChanged`, `resourcesListChanged`,
`resourceSubscriptions`), keeps the stream warm with SSE comments, and ends it
with a `resultType: "complete"` result on shutdown. Closing the stream
cancels the subscription. Progress notifications ride the request's own
response stream the same way: a modern request carrying `progressToken` is
answered with SSE rather than plain JSON.

## MCP Capabilities

| Capability   | Status | Notes |
|-------------|--------|-------|
| Tools        | 48 tools | Full editor control |
| Resources    | 17 static + 3 templates | Live editor state; `resources/subscribe` (legacy) or `subscriptions/listen` (2026-07-28) |
| Prompts      | 8 prompts | Neovim-specific agent workflows |
| Completions  | Supported | Autocomplete for resource URIs and prompt args |
| Logging      | Supported (legacy) | Editor events broadcast to connected clients; removed from 2026-07-28 |
| Progress     | Supported | Real-time status during edit review (awaiting, reviewing, editing) |
| Roots        | Supported (legacy) | Stores client-declared project roots; removed from 2026-07-28 |
| Sampling     | Supported (legacy) | AI completion, explain, fix, refactor, review; for 2026-07-28 clients only as an MRTR `inputRequests` entry |
| MRTR         | Supported (2026-07-28) | `input_required` + `requestState` on `tools/call`, `prompts/get`, `resources/read`; drives client-side edit review |

## Prompts

Agent workflow templates exposed via `prompts/list`. These provide rich, context-aware instructions for clients to use as starting points for neovim-integrated AI tasks:

| Prompt | Description |
|--------|-------------|
| `neovim-prefer` | System instructions to prefer neovim MCP tools over built-in alternatives. Tool catalog, resources, vim commands, best practices. |
| `code-tour` | Explore and document a codebase as a structured tour using neovim navigation tools. |
| `pair-program` | Pair programming mode — agent observes editor state and assists contextually. |
| `diagnostic-repair` | Systematic diagnostic resolution — dependency-ordered, with verification. |
| `navigate` | Guided code exploration — traces paths via LSP, sets marks, populates quickfix. |
| `context-switch` | Resume or transition work context — reads buffers, marks, jumplist, git state. |
| `pr-review-tour` | Interactive PR/branch review tour using exact merge-base scope and `tour_start`. |
| `pr-review-report` | Generate an interactive PR review report using exact merge-base scope. |

## Tools

### Buffers
- `buffer_list` — List open buffers
- `buffer_get_content` — Read buffer contents (with optional line ranges)
- `buffer_open` — Open a file
- `buffer_close` — Close a buffer
- `buffer_edit` — Find-and-replace within a buffer (in-memory)

### Files
- `read_file` — Read a file with line numbers (workspace-scoped)
- `edit_file` — Find-and-replace edit with interactive review
- `write_file` — Create or overwrite a file
- `list_files` — List files and directories
- `search_files` — Search text across workspace (uses ripgrep)
- `run` — Execute a shell command
- `diagnostics` — Get LSP diagnostics for workspace or a file

### Navigation
- `cursor_get` / `cursor_set` — Read/move cursor
- `search` — Search current buffer
- `mark_set` / `mark_get` — Named marks (a-z local, A-Z global)

### LSP
- `lsp_goto_definition` — Jump to definition
- `lsp_references` — Find all references
- `lsp_hover` — Get type/doc info
- `lsp_symbols` — Document symbols
- `lsp_workspace_symbols` — Workspace symbol search
- `lsp_rename` — Rename across project
- `lsp_code_actions` — Get/apply code actions
- `lsp_get_clients` — List active LSP clients

### Quickfix & Location Lists
- `quickfix_set` / `quickfix_get` — Populate quickfix with results
- `loclist_set` — Populate location list

### Windows & Tabs
- `window_list` — List windows
- `window_split` — Split windows
- `window_close` — Close a window
- `tab_list` — List tabs

### Terminal
- `terminal_open` — Open an integrated terminal
- `terminal_send` — Send commands to a terminal
- `terminal_read` — Read recent scrollback and running/exit status from a terminal buffer
- `terminal_wait` — Wait for a terminal to exit, match a pattern, or go idle (no manual polling)

### Tours
- `tour_start` — Start an interactive code tour (all stops in one call)
- `tour_status` — Report the active tour and current stop
- `tour_close` — Close the active tour

### Commands & Options
- `nvim_exec` — Run any Ex command
- `nvim_eval` — Evaluate Vimscript
- `lua_exec` — Execute Lua in Neovim's runtime
- `keymap_list` — List keymaps
- `user_command_list` — List user commands
- `option_get` / `option_set` — Read/write options
- `nvim_info` — Instance info, plugins, cwd
- `notify` — Show a message to the user

## Resources

Live editor state accessible via `resources/read`:

| URI | Description |
|-----|-------------|
| `nvim://buffers` | All open buffers with metadata |
| `nvim://buffer/current` | Current buffer contents |
| `nvim://buffer/{id}` | Specific buffer by number |
| `nvim://selection` | Current visual selection |
| `nvim://cursor` | Cursor position with surrounding context |
| `nvim://diagnostics` | All diagnostics across open buffers |
| `nvim://diagnostics/{bufnr}` | Diagnostics for a specific buffer |
| `nvim://symbols` | Document symbols in current buffer |
| `nvim://quickfix` | Quickfix list contents |
| `nvim://jumplist` | Jump list entries |
| `nvim://loclist` | Location list contents |
| `nvim://marks` | All marks |
| `nvim://changelist` | Change list |
| `nvim://autocmds` | Registered autocommands |
| `nvim://options` | Key editor options |
| `nvim://plugins` | Loaded plugins |
| `nvim://keymaps/{mode}` | Keymaps for a mode (n, i, v, x, etc.) |
| `nvim://cwd` | Working directory and file listing |
| `nvim://git/status` | Git branch and file status |
| `nvim://roots` | Client-declared project roots |

Resources support subscriptions — clients receive `notifications/resources/updated` via SSE when editor state changes.

## Prompt Templates

The prompt templates used by AI assist commands live in `prompts/templates/` as Markdown files with `{placeholder}` variables. You can customize them:

```
prompts/templates/
├── autocomplete.md   — System prompt for code completion
├── explain.md        — System prompt for explain
├── fix.md            — System prompt for diagnostic repair
├── refactor.md       — System prompt for refactoring
└── review.md         — System prompt for code review
```

Available placeholders include: `{filepath}`, `{filetype}`, `{cursor_line}`, `{cursor_col}`, `{lines_before}`, `{lines_after}`, `{current_line}`, `{selection}`, `{diagnostics}`, `{document_symbols}`, `{imports}`, `{enclosing_function}`, `{scope_chain}`, `{node_type}`, `{workspace_root}`, `{open_buffers}`, `{git_diff}`, `{mode}`, `{instructions}`.

## Testing

`tests/conformance/run.sh` is the regression gate for the protocol work: it
boots throwaway headless Neovim instances from the working tree and drives
them over HTTP, covering both protocol eras, `subscriptions/listen` and
request-stream progress, server shutdown, MRTR, and the shipped edit-review
flow end to end. The `review_flow` suite also exercises branch-scope
resolution, editable review buffers, chat completion callbacks, tour
metadata, and follow-up chats with a deterministic fake ACP agent. It needs
only `nvim` and `python3`.

```sh
tests/conformance/run.sh              # every suite
tests/conformance/run.sh --keep mrtr  # one suite, keep the logs
```

See `tests/conformance/README.md` for the suite list and how to add checks.
CI runs it on every push and pull request alongside `stylua --check`.

## Architecture

```
┌─────────────┐        HTTP POST /mcp        ┌─────────────┐
│ Claude Code │ ──────────────────────────────▶│   Neovim    │
│   / Goose   │ ◀──────────────────────────────│  agent-nvim   │
│   / Kiro    │        JSON-RPC response       │   plugin    │
└─────────────┘                                └─────────────┘
       │                                             │
   GET /mcp (SSE)                              vim.api / vim.lsp
   ◀── notifications                           vim.fn / vim.uv
       │                                             │
  sampling/createMessage ──▶ LLM ──▶ response  autocommands →
  (AI assist features)                         event broadcast
```

The plugin uses Neovim's built-in libuv bindings (`vim.uv`) to run an HTTP server directly in the editor process. All tool handlers execute on the main Neovim thread via `vim.schedule`, ensuring safe access to the API.

**Sampling flow:** When you trigger an AI assist command (`<leader>ac`, etc.), the plugin sends a `sampling/createMessage` request over the existing SSE connection to the client. The client routes it to its LLM provider and returns the response. This means you get AI features using whatever model/provider the client is configured with — no separate API key needed in Neovim.

## Security

- The server only listens on localhost by default
- CORS is restricted to localhost origins (no arbitrary web page access)
- `lua_exec`, `nvim_exec`, `nvim_eval`, and `run` execute arbitrary code — disable with `allow_code_execution = false`
- No authentication (any local process can connect) — suitable for single-user development machines
- Sampling requests only go to already-connected clients (never to external services)

## License

MIT
