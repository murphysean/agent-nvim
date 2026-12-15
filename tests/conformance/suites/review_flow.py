#!/usr/bin/env python3
"""Branch review scope, review buffers, chat callbacks, and tour/chat handoff.

usage: review_flow.py <base-url>

The runner prepares a temporary Git repository with:
  main:     A -- C        (C exists only on the base branch)
  feature:  A -- B        (B is the branch under review)
plus an uncommitted edit in the feature worktree. The review must compare
merge-base(A) to HEAD(B), excluding both C and the dirty working-tree edit.
"""

import json
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))

from probe import main, result_of, text_of  # noqa: E402

WORKSPACE = os.environ.get("AGENT_NVIM_CONFORMANCE_WORKSPACE") or os.getcwd()
FAKE_AGENT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "lib", "fake_acp_agent.py"))


def git(*args):
    return subprocess.check_output(["git", "-C", WORKSPACE] + list(args), text=True).strip()


def lua(client, code, id=900):
    code = code.replace("__FAKE_AGENT__", json.dumps(FAKE_AGENT)).replace("__WORKSPACE__", json.dumps(WORKSPACE))
    status, _, body = client.tool("lua_exec", {"code": code, "verbose": True, "context": "current"}, id=id)
    assert status == 200, (status, body)
    res = result_of(body)
    assert not res.get("isError"), body
    return text_of(body)


def lua_json(client, code, id=900):
    return json.loads(lua(client, code, id=id))


def wait_until(fn, timeout=8.0, step=0.05):
    deadline = time.time() + timeout
    while time.time() < deadline:
        val = fn()
        if val:
            return val
        time.sleep(step)
    return None


def run(client, check):
    expected_mb = git("merge-base", "main", "HEAD")
    expected_head = git("rev-parse", "HEAD")
    expected_base = git("rev-parse", "main")

    check.section("1. deterministic merge-base scope excludes base-only and working-tree changes")
    scope = lua_json(
        client,
        """
        local s, err = require('agent-nvim.review_scope').resolve_branch({ base = 'main' })
        assert(s, err)
        result = s
        """,
    )
    check.check("base ref is resolved explicitly", scope["base_ref"] == "main", scope["base_ref"])
    check.check("base oid is exact", scope["base_oid"] == expected_base, scope["base_oid"])
    check.check("merge-base is exact", scope["merge_base"] == expected_mb, scope["merge_base"])
    check.check("HEAD oid is exact", scope["head_oid"] == expected_head, scope["head_oid"])
    check.check("branch is feature", scope["head_name"] == "feature", scope["head_name"])
    check.check("only the feature commit is in scope", scope["commit_count"] == 1, scope["commit_count"])
    check.check(
        "only feature.txt changed",
        [f["path"] for f in scope["files"]] == ["feature.txt"],
        scope["files"],
    )
    check.check("dirty worktree is reported", scope["worktree_dirty"] is True, scope["worktree_dirty"])
    check.check("scope is not empty", scope["empty"] is False, scope["empty"])

    default_scope = lua_json(
        client,
        """
        local s, err = require('agent-nvim.review_scope').resolve_branch()
        assert(s, err)
        result = { base_ref = s.base_ref, head_name = s.head_name }
        """,
    )
    check.check("default base falls back to main", default_scope["base_ref"] == "main", default_scope)
    check.check("default head is the current branch", default_scope["head_name"] == "feature", default_scope)

    prompt_context = lua(
        client,
        """
        local s = assert(require('agent-nvim.review_scope').resolve_branch({ base = 'main' }))
        result = require('agent-nvim.review_scope').prompt_context(s)
        """,
    )
    check.check("prompt uses exact merge-base/head diff", ("git diff --no-color %s %s" % (expected_mb, expected_head)) in prompt_context, prompt_context)
    check.check("prompt uses merge-base blob reads", ("git show %s:<path>" % expected_mb) in prompt_context, prompt_context)
    check.check("prompt has no HEAD~5 fallback", "HEAD~5" not in prompt_context, prompt_context)
    check.check("prompt has no ambiguous diff <base>", "git diff --no-color main " not in prompt_context, prompt_context)

    check.section("2. review records and editable review buffers")
    record_info = lua_json(
        client,
        """
        local scope = assert(require('agent-nvim.review_scope').resolve_branch({ base = 'main' }))
        local sessions = require('agent-nvim.review_sessions')
        local rec = sessions.create(scope, { title = 'Test review' })
        sessions.update(rec.id, { review_markdown = '# Review\\n\\nInitial body' })
        local scratch = vim.api.nvim_create_buf(false, true)
        vim.b[scratch].agent_review_id = rec.id
        local by_buffer = sessions.for_buffer(scratch) == rec
        local latest = sessions.latest() == rec
        local rec2 = sessions.create(scope, { title = 'Second review' })
        local latest_is_second = sessions.latest() == rec2
        local ctx = sessions.context_text(rec, { question = 'Why?' })
        local seeded = sessions.followup_system_prompt(rec)
        result = {
          id = rec.id,
          by_buffer = by_buffer,
          latest = latest,
          latest_is_second = latest_is_second,
          context_has_scope = ctx:find('Resolved Review Scope', 1, true) ~= nil,
          context_has_review = ctx:find('Initial body', 1, true) ~= nil,
          context_has_question = ctx:find('Why?', 1, true) ~= nil,
          seeded_has_context = type(seeded) == 'table' and seeded.text:find('Code Review Follow-up Context', 1, true) ~= nil,
        }
        """,
    )
    check.check("review id is stable and non-empty", record_info["id"].startswith("review-"), record_info["id"])
    check.check("record is found from its buffer", record_info["by_buffer"] is True, record_info)
    check.check("latest record is the new review", record_info["latest"] is True, record_info)
    check.check("latest record is deterministic within one second", record_info["latest_is_second"] is True, record_info)
    check.check("follow-up context contains exact scope", record_info["context_has_scope"] is True, record_info)
    check.check("follow-up context contains review markdown", record_info["context_has_review"] is True, record_info)
    check.check("follow-up context contains the question", record_info["context_has_question"] is True, record_info)
    check.check("seeded chat system prompt contains review context", record_info["seeded_has_context"] is True, record_info)

    save_path = os.path.join(WORKSPACE, "saved-review.md")
    buffer_info = lua_json(
        client,
        """
        local scope = assert(require('agent-nvim.review_scope').resolve_branch({ base = 'main' }))
        local sessions = require('agent-nvim.review_sessions')
        local doc = require('agent-nvim.review_document')
        local rec = sessions.create(scope, { title = 'Buffer review' })
        local buf = assert(doc.open(rec, '# Buffer Review\\n\\nFinding at `feature.txt:1`'))
        vim.api.nvim_buf_set_lines(buf, -1, -1, false, { '', 'Edited in Neovim' })
        local before = sessions.review_markdown(rec)
        local ok, err = pcall(function()
          vim.api.nvim_buf_call(buf, function()
            vim.cmd('write! ' .. vim.fn.fnameescape(__SAVE_PATH__))
          end)
        end)
        result = {
          buf = buf,
          name = vim.api.nvim_buf_get_name(buf),
          buftype = vim.bo[buf].buftype,
          bufhidden = vim.bo[buf].bufhidden,
          filetype = vim.bo[buf].filetype,
          listed = vim.bo[buf].buflisted,
          modified = vim.bo[buf].modified,
          linked = vim.b[buf].agent_review_id == rec.id,
          edited_tracked = before:find('Edited in Neovim', 1, true) ~= nil,
          write_ok = ok,
          write_err = tostring(err),
        }
        """.replace("__SAVE_PATH__", json.dumps(save_path)),
    )
    check.check("review buffer has the expected name", buffer_info["name"].startswith("agent-review://feature-"), buffer_info["name"])
    check.check("review buffer is an editable nofile scratch buffer", buffer_info["buftype"] == "nofile" and buffer_info["bufhidden"] == "hide", buffer_info)
    check.check("review buffer is Markdown", buffer_info["filetype"] == "markdown", buffer_info)
    check.check("review buffer is listed", buffer_info["listed"] is True, buffer_info)
    check.check("review buffer is not left modified", buffer_info["modified"] is False, buffer_info)
    check.check("review buffer links back to its record", buffer_info["linked"] is True, buffer_info)
    check.check("edits are visible to follow-up context", buffer_info["edited_tracked"] is True, buffer_info)
    check.check("review buffer can be saved explicitly", buffer_info["write_ok"] is True and os.path.isfile(save_path), buffer_info)
    with open(save_path) as fh:
        saved = fh.read()
    check.check("saved file contains the review markdown", "# Buffer Review" in saved and "Edited in Neovim" in saved, saved)

    check.section("3. chat completion callbacks and background sessions")
    callback = lua_json(
        client,
        """
        local chat = require('agent-nvim.chat')
        local sessions = require('agent-nvim.chat.sessions')
        chat.shutdown()
        local spawn = { command = 'python3', args = { '-u', __FAKE_AGENT__ } }
        local visible = chat.new({ spawn = spawn, include_bridge = false, show = true })
        vim.wait(10000, function() return visible.session and visible.session:state() == 'ready' end, 50)
        local active_before = sessions.active().id
        local win_before = vim.api.nvim_get_current_win()
        local hidden = chat.new({ spawn = spawn, include_bridge = false, show = false })
        vim.wait(10000, function() return hidden.session and hidden.session:state() == 'ready' end, 50)
        vim.wait(100)
        local active_after = sessions.active().id
        local win_after = vim.api.nvim_get_current_win()
        local hidden_background = hidden.background
        _G.__review_done = nil
        chat.send('Hello review', {
          chat = hidden,
          on_done = function(err, stop_reason, final_text, done_chat)
            _G.__review_done = {
              has_err = err ~= nil,
              stop_reason = stop_reason,
              final_text = final_text,
              same_chat = done_chat == hidden,
            }
          end,
        })
        vim.wait(10000, function() return _G.__review_done ~= nil end, 50)
        local done = _G.__review_done
        _G.__review_done = nil
        chat.send('Second turn', {
          chat = hidden,
          on_done = function(err, stop_reason, final_text)
            _G.__review_done = { has_err = err ~= nil, stop_reason = stop_reason, final_text = final_text }
          end,
        })
        vim.wait(10000, function() return _G.__review_done ~= nil end, 50)
        local second = _G.__review_done
        _G.__review_done = nil
        chat.focus(hidden)
        result = {
          active_preserved = active_before == active_after and active_after == visible.id,
          window_preserved = win_before == win_after,
          hidden_background = hidden_background,
          foregrounded = hidden.background == false and sessions.active().id == hidden.id,
          first_has_err = done.has_err,
          first_stop = done.stop_reason,
          first_text = done.final_text,
          first_same_chat = done.same_chat,
          second_has_err = second.has_err,
          second_stop = second.stop_reason,
          second_text = second.final_text,
        }
        chat.shutdown()
        """,
        id=910,
    )
    check.check("creating a hidden chat preserves the active chat", callback["active_preserved"] is True, callback)
    check.check("hidden chat readiness does not steal window focus", callback["window_preserved"] is True, callback)
    check.check("chat.new({show=false}) marks a background chat", callback["hidden_background"] is True, callback)
    check.check("chat.focus foregrounds the hidden chat", callback["foregrounded"] is True, callback)
    check.check("first on_done receives no error", callback["first_has_err"] is False, callback)
    check.check("first on_done receives end_turn", callback["first_stop"] == "end_turn", callback)
    check.check("first on_done receives final assistant text", callback["first_text"] == "ECHO: Hello review", callback)
    check.check("on_done receives the originating chat", callback["first_same_chat"] is True, callback)
    check.check("second on_done receives its own final text", callback["second_text"] == "ECHO: Second turn", callback)

    check.section("4. review_flow creates the review buffer and offers tour/chat")
    ask_flow = lua_json(
        client,
        """
        local plugin = require('agent-nvim')
        plugin.config.code_review = { default_base = nil, tour = 'ask', offer_chat = true }
        local flow = require('agent-nvim.review_flow')
        _G.__review_menu = nil
        vim.ui.select = function(items, opts, cb)
          local labels = {}
          for _, item in ipairs(items) do
            table.insert(labels, type(item) == 'table' and (item.label or tostring(item)) or tostring(item))
          end
          _G.__review_menu = { prompt = opts.prompt, labels = labels }
          for _, item in ipairs(items) do
            if type(item) == 'table' and item.id == 'dismiss' then
              cb(item)
              return
            end
          end
          cb(nil)
        end
        local spawn = { command = 'python3', args = { '-u', __FAKE_AGENT__ } }
        local rec = assert(flow.start({ base = 'main', spawn = spawn }))
        vim.wait(12000, function() return rec.review_bufnr ~= nil and _G.__review_menu ~= nil end, 50)
        local buf = rec.review_bufnr
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\\n')
        local chat = require('agent-nvim.chat.sessions').get(rec.chat_id)
        result = {
          review_markdown = rec.review_markdown,
          buffer_matches = text == rec.review_markdown,
          buffer_starts_echo = rec.review_markdown:find('ECHO: # Branch Code Review', 1, true) ~= nil,
          menu_prompt = _G.__review_menu.prompt,
          menu_labels = _G.__review_menu.labels,
          chat_background = chat and chat.background or false,
          chat_scope_ok = rec.scope.merge_base == __MERGE_BASE__,
          context_record_ok = flow.context_record() == rec,
          review_id = rec.id,
        }
        _G.__review_menu = nil
        """.replace("__MERGE_BASE__", json.dumps(expected_mb)),
        id=920,
    )
    check.check("review turn produced Markdown", ask_flow["review_markdown"].startswith("ECHO: # Branch Code Review"), ask_flow["review_markdown"][:120])
    check.check("review buffer contains the final assistant text", ask_flow["buffer_matches"] is True, ask_flow)
    check.check("review chat stays in the background", ask_flow["chat_background"] is True, ask_flow)
    check.check("review used the exact resolved scope", ask_flow["chat_scope_ok"] is True, ask_flow)
    check.check("current review buffer resolves its record", ask_flow["context_record_ok"] is True, ask_flow)
    check.check("review-ready menu offers a tour", "Start interactive tour" in ask_flow["menu_labels"], ask_flow["menu_labels"])
    check.check("review-ready menu offers a follow-up chat", "Open follow-up chat" in ask_flow["menu_labels"], ask_flow["menu_labels"])
    check.check("review-ready menu can dismiss", "Not now" in ask_flow["menu_labels"], ask_flow["menu_labels"])

    never_flow = lua_json(
        client,
        """
        local plugin = require('agent-nvim')
        plugin.config.code_review = { default_base = nil, tour = 'never', offer_chat = true }
        local flow = require('agent-nvim.review_flow')
        _G.__review_menu = nil
        vim.ui.select = function(items, opts, cb)
          local labels = {}
          for _, item in ipairs(items) do
            table.insert(labels, type(item) == 'table' and (item.label or tostring(item)) or tostring(item))
          end
          _G.__review_menu = { prompt = opts.prompt, labels = labels }
          cb(nil)
        end
        local spawn = { command = 'python3', args = { '-u', __FAKE_AGENT__ } }
        local rec = assert(flow.start({ base = 'main', spawn = spawn }))
        vim.wait(12000, function() return rec.review_bufnr ~= nil and _G.__review_menu ~= nil end, 50)
        result = {
          labels = _G.__review_menu.labels,
          tour_requested = rec.tour_requested == true,
        }
        _G.__review_menu = nil
        """,
        id=923,
    )
    check.check("tour='never' hides the tour action", "Start interactive tour" not in never_flow["labels"], never_flow)
    check.check("tour='never' still offers follow-up chat", "Open follow-up chat" in never_flow["labels"], never_flow)
    check.check("tour='never' does not request a tour", never_flow["tour_requested"] is False, never_flow)

    empty_flow = lua_json(
        client,
        """
        local flow = require('agent-nvim.review_flow')
        local sessions = require('agent-nvim.chat.sessions')
        local before = #sessions.list()
        local rec, err = flow.start({ base = 'main', head = 'main' })
        result = {
          no_record = rec == nil,
          empty_error = err == 'empty',
          no_chat_created = #sessions.list() == before,
        }
        """,
        id=924,
    )
    check.check("empty committed scope returns no review", empty_flow["no_record"] is True, empty_flow)
    check.check("empty committed scope reports 'empty'", empty_flow["empty_error"] is True, empty_flow)
    check.check("empty committed scope does not open a chat", empty_flow["no_chat_created"] is True, empty_flow)

    always_flow = lua_json(
        client,
        """
        local plugin = require('agent-nvim')
        plugin.config.code_review = { default_base = nil, tour = 'always', offer_chat = true }
        local flow = require('agent-nvim.review_flow')
        _G.__review_menu = nil
        vim.ui.select = function(_, _, cb) cb(nil) end
        local spawn = { command = 'python3', args = { '-u', __FAKE_AGENT__ } }
        local rec = assert(flow.start({ base = 'main', spawn = spawn }))
        vim.wait(12000, function() return rec.review_bufnr ~= nil and rec.tour_requested == true end, 50)
        local chat = require('agent-nvim.chat.sessions').get(rec.chat_id)
        vim.wait(10000, function() return chat and chat.session and not chat.session:is_busy() end, 50)
        result = {
          tour_requested = rec.tour_requested == true,
          tour_started = rec.tour_started == true,
          menu_shown = _G.__review_menu ~= nil,
          same_chat = rec.chat_id ~= nil,
        }
        """,
        id=921,
    )
    check.check("tour='always' requests a tour without a menu", always_flow["tour_requested"] is True and always_flow["menu_shown"] is False, always_flow)
    check.check("fake agent did not actually start a tour", always_flow["tour_started"] is False, always_flow)

    followup = lua_json(
        client,
        """
        local plugin = require('agent-nvim')
        plugin.config.code_review = { default_base = nil, tour = 'ask', offer_chat = true }
        plugin.config.acp = vim.tbl_extend('force', plugin.config.acp or {}, {
          command = 'python3',
          args = { '-u', __FAKE_AGENT__ },
        })
        local flow = require('agent-nvim.review_flow')
        local sessions = require('agent-nvim.chat.sessions')
        local scope = assert(require('agent-nvim.review_scope').resolve_branch({ base = 'main' }))
        local review_sessions = require('agent-nvim.review_sessions')
        local rec = review_sessions.create(scope, { title = 'Follow-up review' })
        review_sessions.update(rec.id, {
          review_markdown = '# Follow-up Review\\n\\nFinding: test the fallback path.',
          chat_id = 'missing-chat',
        })
        local chat = flow.open_followup_chat(rec, { question = 'DUMP_SYS_PROMPT' })
        vim.wait(6000, function() return chat.session and chat.session:state() == 'ready' end, 50)
        vim.wait(6000, function()
          local text = table.concat(vim.api.nvim_buf_get_lines(chat.buf, 0, -1, false), '\\n')
          return text:find('SYSPROMPT:', 1, true) ~= nil
        end, 50)
        local text = table.concat(vim.api.nvim_buf_get_lines(chat.buf, 0, -1, false), '\\n')
        result = {
          new_chat = chat.id ~= 'missing-chat',
          background = chat.background,
          active = sessions.active().id == chat.id,
          context_seeded = text:find('Code Review Follow-up Context', 1, true) ~= nil,
          review_seeded = text:find('Finding: test the fallback path.', 1, true) ~= nil,
          question_sent = text:find('SYSPROMPT:', 1, true) ~= nil,
          record_chat_updated = rec.chat_id == chat.id,
        }
        _G.__followup_chat_id = chat.id
        """,
        id=922,
    )
    check.check("missing originating chat creates a new session", followup["new_chat"] is True, followup)
    check.check("new follow-up chat is foregrounded", followup["background"] is False and followup["active"] is True, followup)
    check.check("seeded system prompt contains review context", followup["context_seeded"] is True, followup)
    check.check("seeded system prompt contains review markdown", followup["review_seeded"] is True, followup)
    check.check("follow-up record points at the new chat", followup["record_chat_updated"] is True, followup)

    check.section("5. tour metadata, review context, and end-of-tour chat offer")
    tour_info = lua_json(
        client,
        """
        local plugin = require('agent-nvim')
        plugin.config.code_review = { default_base = nil, tour = 'ask', offer_chat = true }
        local review_sessions = require('agent-nvim.review_sessions')
        local scope = assert(require('agent-nvim.review_scope').resolve_branch({ base = 'main' }))
        local rec = review_sessions.create(scope, { title = 'Tour review' })
        review_sessions.update(rec.id, {
          review_markdown = '# Tour Review',
          chat_id = _G.__followup_chat_id,
        })
        _G.__tour_menu = nil
        vim.ui.select = function(items, opts, cb)
          _G.__tour_menu = { prompt = opts.prompt, items = items }
          for _, item in ipairs(items) do
            if item == 'Not now' then cb(item) return end
          end
          cb(nil)
        end
        local tour = require('agent-nvim.tour')
        local started, err = tour.start({
          title = 'Feature Tour',
          summary = 'Verdict: REQUEST_CHANGES',
          base_ref = 'main',
          review_id = rec.id,
          stops = {
            {
              title = 'Core change',
              file = 'feature.txt',
              start_line = 1,
              end_line = 2,
              narration = 'The feature entry point.',
              annotations = { { line = 1, kind = 'warn', text = 'Check edge cases' } },
            },
          },
        })
        assert(started, err)
        local status = tour.status()
        local context = review_sessions.context_text(rec)
        local saved = __WORKSPACE__ .. '/tour.json'
        local save_ok, save_path = tour.save(saved)
        tour.next()
        vim.wait(5000, function() return _G.__tour_menu ~= nil end, 50)
        local saved_review_id = nil
        local fh = io.open(saved, 'r')
        if fh then
          local decoded = vim.json.decode(fh:read('*a'))
          fh:close()
          saved_review_id = decoded.review_id
        end
        tour.close()
        result = {
          started = started ~= nil,
          review_id = rec.id,
          status_review_id = status and status.review_id or nil,
          status_summary = status and status.summary or nil,
          status_stops = status and #status.stops or 0,
          record_tour_started = rec.tour_started == true,
          record_tour_title = rec.tour and rec.tour.title or nil,
          context_has_tour = context:find('## Tour', 1, true) ~= nil,
          context_has_stop = context:find('Core change', 1, true) ~= nil,
          context_has_annotation = context:find('Check edge cases', 1, true) ~= nil,
          context_has_summary = context:find('Verdict: REQUEST_CHANGES', 1, true) ~= nil,
          offer_prompt = _G.__tour_menu and _G.__tour_menu.prompt or nil,
          offered_once = rec.tour_chat_offered == true,
          save_ok = save_ok == true,
          save_path = save_path,
          saved_review_id = saved_review_id,
        }
        _G.__tour_menu = nil
        """,
        id=930,
    )
    check.check("tour starts with review metadata", tour_info["started"] is True and tour_info["status_review_id"] == tour_info["review_id"], tour_info)
    check.check("tour status includes summary", tour_info["status_summary"] == "Verdict: REQUEST_CHANGES", tour_info)
    check.check("tour status includes stops", tour_info["status_stops"] == 1, tour_info)
    check.check("review record is linked to the started tour", tour_info["record_tour_started"] is True and tour_info["record_tour_title"] == "Feature Tour", tour_info)
    check.check("follow-up context includes tour stops", tour_info["context_has_tour"] is True and tour_info["context_has_stop"] is True, tour_info)
    check.check("follow-up context includes tour annotations", tour_info["context_has_annotation"] is True, tour_info)
    check.check("follow-up context includes tour summary", tour_info["context_has_summary"] is True, tour_info)
    check.check("end-of-tour offers a follow-up chat", tour_info["offer_prompt"] is not None and "Tour complete" in tour_info["offer_prompt"], tour_info)
    check.check("end-of-tour offer is recorded once", tour_info["offered_once"] is True, tour_info)
    check.check("saved tour includes review id", tour_info["save_ok"] is True and tour_info["saved_review_id"] is not None, tour_info)

    ask_info = lua_json(
        client,
        """
        local review_sessions = require('agent-nvim.review_sessions')
        local scope = assert(require('agent-nvim.review_scope').resolve_branch({ base = 'main' }))
        local rec = review_sessions.create(scope, { title = 'Ask review' })
        review_sessions.update(rec.id, { review_markdown = '# Ask Review', chat_id = _G.__followup_chat_id })
        local tour = require('agent-nvim.tour')
        local started, err = tour.start({
          title = 'Ask Tour',
          review_id = rec.id,
          stops = { { title = 'Stop', file = 'feature.txt', start_line = 1, narration = 'Narration' } },
        })
        assert(started, err)
        tour.ask('Why is this risky?')
        local chat = require('agent-nvim.chat.sessions').get(rec.chat_id)
        vim.wait(10000, function()
          local text = table.concat(vim.api.nvim_buf_get_lines(chat.buf, 0, -1, false), '\\n')
          return text:find('Why is this risky?', 1, true) ~= nil
        end, 50)
        local text = table.concat(vim.api.nvim_buf_get_lines(chat.buf, 0, -1, false), '\\n')
        tour.close()
        result = {
          routed_to_review_chat = require('agent-nvim.chat.sessions').active().id == rec.chat_id,
          question_grounded = text:find("Tour 'Ask Tour'", 1, true) ~= nil,
          question_sent = text:find('Why is this risky?', 1, true) ~= nil,
        }
        """,
        id=931,
    )
    check.check("tour ask reuses the originating review chat", ask_info["routed_to_review_chat"] is True, ask_info)
    check.check("tour ask is grounded in the stop", ask_info["question_grounded"] is True, ask_info)
    check.check("tour ask sends the question", ask_info["question_sent"] is True, ask_info)

    check.section("6. MCP PR review prompts share merge-base semantics")
    prompt_info = lua_json(
        client,
        """
        require('agent-nvim.prompts.pr_review_tour')
        require('agent-nvim.prompts.pr_review_report')
        local prompts = require('agent-nvim.mcp.prompts')
        local ok_tour, tour = prompts.get('pr-review-tour', { target = 'main' })
        local ok_report, report = prompts.get('pr-review-report', { target = 'main' })
        local tour_text = ok_tour and tour.messages[1].content.text or ''
        local report_text = ok_report and report.messages[1].content.text or ''
        result = {
          tour_ok = ok_tour == true,
          report_ok = ok_report == true,
          tour_exact = tour_text:find(__MERGE_BASE__, 1, true) ~= nil and tour_text:find(__HEAD__, 1, true) ~= nil,
          report_exact = report_text:find(__MERGE_BASE__, 1, true) ~= nil and report_text:find(__HEAD__, 1, true) ~= nil,
          tour_no_fallback = tour_text:find('HEAD~5', 1, true) == nil,
          report_no_fallback = report_text:find('HEAD~5', 1, true) == nil,
        }
        """.replace("__MERGE_BASE__", json.dumps(expected_mb)).replace("__HEAD__", json.dumps(expected_head)),
        id=940,
    )
    check.check("pr-review-tour prompt resolves", prompt_info["tour_ok"] is True, prompt_info)
    check.check("pr-review-report prompt resolves", prompt_info["report_ok"] is True, prompt_info)
    check.check("pr-review-tour uses exact merge-base/head", prompt_info["tour_exact"] is True, prompt_info)
    check.check("pr-review-report uses exact merge-base/head", prompt_info["report_exact"] is True, prompt_info)
    check.check("pr-review-tour has no HEAD~5 fallback", prompt_info["tour_no_fallback"] is True, prompt_info)
    check.check("pr-review-report has no HEAD~5 fallback", prompt_info["report_no_fallback"] is True, prompt_info)

    check.section("7. user commands and keymap")
    commands = lua_json(
        client,
        """
        local function has_command(name)
          return vim.fn.exists(':' .. name) == 2
        end
        local map = vim.fn.maparg('<leader>ab', 'n', false, true)
        result = {
          branch = has_command('AgentReviewBranch'),
          tour = has_command('AgentReviewTour'),
          chat = has_command('AgentReviewChat'),
          keymap = type(map) == 'table' and map.desc == 'AI review of current branch',
        }
        """,
        id=950,
    )
    check.check(":AgentReviewBranch exists", commands["branch"] is True, commands)
    check.check(":AgentReviewTour compatibility alias exists", commands["tour"] is True, commands)
    check.check(":AgentReviewChat exists", commands["chat"] is True, commands)
    check.check("<leader>ab is mapped", commands["keymap"] is True, commands)

    lua(client, "require('agent-nvim.chat').shutdown()", id=999)


if __name__ == "__main__":
    sys.exit(main(run, "review_flow"))
