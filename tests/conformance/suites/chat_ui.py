#!/usr/bin/env python3
"""Workspace-native dual-window chat UI, terminal composer, and gf/gd navigation.

usage: chat_ui.py <base-url>
"""

import json
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))

from probe import main, result_of, text_of  # noqa: E402

WORKSPACE = os.environ.get("AGENT_NVIM_CONFORMANCE_WORKSPACE") or os.getcwd()
FAKE_AGENT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "lib", "fake_acp_agent.py"))


def lua(client, code, id=800):
    status, _, body = client.tool("lua_exec", {"code": code, "verbose": True, "context": "current"}, id=id)
    assert status == 200, (status, body)
    res = result_of(body)
    assert not res.get("isError"), body
    return text_of(body)


def wait_until(fn, timeout=6.0, step=0.05):
    deadline = time.time() + timeout
    while time.time() < deadline:
        val = fn()
        if val:
            return val
        time.sleep(step)
    return None


def get_transcript(client):
    return lua(
        client,
        """
        local c = require('agent-nvim.chat.sessions').active()
        result = (c and vim.api.nvim_buf_is_valid(c.buf))
          and table.concat(vim.api.nvim_buf_get_lines(c.buf, 0, -1, false), '\\n')
          or ''
        """,
    )


def run(client, check):
    # Create a real code file first so workspace has an active code buffer.
    demo_file = os.path.join(WORKSPACE, "src_demo.lua")
    with open(demo_file, "w") as fh:
        lines = ["-- header %d" % i for i in range(1, 14)]
        lines.append("local M = {}")
        lines.append("function M.compute_magic_value(x)")
        lines.append("  return x * 2")
        lines.append("end")
        lines.append("return M")
        fh.write("\n".join(lines) + "\n")

    lua(client, "vim.cmd('edit ' .. vim.fn.fnameescape(vim.fn.getcwd() .. '/src_demo.lua'))")
    # Section 5's wrap checks assume an 80-column composer grid. In the split
    # layout the composer is as wide as the chat column, so pin that to 80.
    lua(client, "vim.o.columns = 180; require('agent-nvim').config.chat.split = { position = 'right', size = 80 }")

    check.section("1. split layout (transcript split off the code window, composer below it, own chat tabs)")
    layout = json.loads(
        lua(
            client,
            """
            local chat = require('agent-nvim.chat')
            local input = require('agent-nvim.chat.input')
            local c = chat.new({
              spawn = { command = 'python3', args = { '-u', %s } },
              include_bridge = false,
              show = true,
            })
            local main_win = vim.fn.bufwinid(c.buf)
            local term_win = input.window()
            local term_buf = input.buffer()
            local code_buf = vim.fn.bufnr(vim.fn.getcwd() .. '/src_demo.lua')
            local code_win = vim.fn.bufwinid(code_buf)
            local chat_pos = main_win ~= -1 and vim.fn.win_screenpos(main_win) or { 0, 0 }
            local term_pos = term_win and vim.fn.win_screenpos(term_win) or { 0, 0 }
            local code_pos = code_win ~= -1 and vim.fn.win_screenpos(code_win) or { 0, 0 }
            local wb = main_win ~= -1
              and vim.api.nvim_eval_statusline(vim.wo[main_win].winbar, { winid = main_win, use_winbar = true }).str
              or ''
            result = {
              code_win_kept = code_win ~= -1 and code_win ~= main_win,
              chat_right_of_code = chat_pos[2] > code_pos[2],
              term_below_chat = term_pos[2] == chat_pos[2] and term_pos[1] > chat_pos[1],
              winbar = wb,
              chat_buf = c.buf,
              chat_name = vim.api.nvim_buf_get_name(c.buf),
              chat_listed = vim.bo[c.buf].buflisted,
              chat_modifiable = vim.bo[c.buf].modifiable,
              chat_ft = vim.bo[c.buf].filetype,
              main_win_valid = main_win ~= -1,
              term_win_valid = term_win ~= nil and term_win ~= -1,
              distinct_wins = main_win ~= term_win,
              term_buftype = term_buf and vim.bo[term_buf].buftype or '',
              focused_win = vim.api.nvim_get_current_win(),
              term_win = term_win,
            }
            """
            % json.dumps(FAKE_AGENT),
        )
    )
    check.check("transcript buffer is unlisted (kept out of tabufline/:ls)", layout["chat_listed"] is False, layout)
    check.check("code window stays open beside the transcript split", layout["code_win_kept"] and layout["chat_right_of_code"], layout)
    check.check("composer sits below the transcript in the same column", layout["term_below_chat"], layout)
    check.check("transcript winbar shows a tab for the chat and a + tab", "chat 1" in layout["winbar"] and " + " in layout["winbar"], layout)
    check.check("transcript buffer is read-only (modifiable=false)", layout["chat_modifiable"] is False, layout)
    check.check("transcript and composer live in two distinct windows", layout["main_win_valid"] and layout["term_win_valid"] and layout["distinct_wins"], layout)
    check.check("composer buffer is a genuine Neovim terminal buffer", layout["term_buftype"] == "terminal", layout)
    check.check("composer terminal window receives initial focus", layout["focused_win"] == layout["term_win"], layout)

    wait_until(
        lambda: lua(client, "local c = require('agent-nvim.chat.sessions').active(); result = tostring(c and c.session and c.session:state())")
        == "ready"
    )

    check.section("2. terminal composer typing, multiline paste, queueing, /pop, and Ctrl-G steering")
    # Multi-line paste must NOT auto-submit until \r!
    draft_state = json.loads(
        lua(
            client,
            """
            local input = require('agent-nvim.chat.input')
            input.feed('first pasted line\\nsecond pasted line')
            local c = require('agent-nvim.chat.sessions').active()
            result = { busy = c.session:is_busy(), transcript = table.concat(vim.api.nvim_buf_get_lines(c.buf, 0, -1, false), '\\n') }
            """,
        )
    )
    check.check("multiline paste does not prematurely submit", not draft_state["busy"] and "first pasted line" not in draft_state["transcript"], draft_state)

    # Press Enter (\r) to submit the multiline draft
    lua(client, "require('agent-nvim.chat.input').feed('\\r')")
    ok_ml = wait_until(lambda: "ECHO: first pasted line\nsecond pasted line" in get_transcript(client) or "first pasted line" in get_transcript(client))
    check.check("pressing Enter submits the multiline prompt", bool(ok_ml), get_transcript(client))
    wait_until(lambda: lua(client, "result = tostring(require('agent-nvim.chat.sessions').active().session:is_busy())") == "false")

    # Start a slow turn from composer, type a queued prompt, test /pop, then steer with Ctrl-G (\a)!
    lua(client, "require('agent-nvim.chat.input').feed('SLOW_from_composer\\r')")
    wait_until(lambda: "chunk_1" in get_transcript(client))

    lua(client, "require('agent-nvim.chat.input').feed('draft_to_pop\\r')")
    check.check("Enter while streaming queues prompt", "[queued #1] draft_to_pop" in get_transcript(client), get_transcript(client))

    # /pop brings `draft_to_pop` back into the composer draft buffer, then we append `_edited` and hit Ctrl-G (\a)!
    lua(client, "require('agent-nvim.chat.input').feed('/pop\\r')")
    lua(client, "require('agent-nvim.chat.input').feed('_steered\\a')")

    ok_steered = wait_until(lambda: "ECHO: draft_to_pop_steered" in get_transcript(client), timeout=5.0)
    check.check("/pop restored draft into composer and Ctrl-G steered immediately", bool(ok_steered), get_transcript(client))
    wait_until(lambda: lua(client, "result = tostring(require('agent-nvim.chat.sessions').active().session:is_busy())") == "false")

    # Verify transcript is STILL modifiable=false after streaming & card updates!
    mod_after = lua(client, "result = tostring(vim.bo[require('agent-nvim.chat.sessions').active().buf].modifiable)")
    check.check("transcript remains modifiable=false after streaming", mod_after == "false", mod_after)

    check.section("3. goto file:line (gf/<CR>) and goto function/symbol (gd/<CR>) from transcript")
    lua(client, "require('agent-nvim.chat').send('See src_demo.lua:16:3 and call M.compute_magic_value now')")
    wait_until(lambda: "ECHO: See src_demo.lua:16:3 and call M.compute_magic_value now" in get_transcript(client))

    jump_file = json.loads(
        lua(
            client,
            """
            local c = require('agent-nvim.chat.sessions').active()
            local win = vim.fn.bufwinid(c.buf)
            vim.api.nvim_set_current_win(win)
            -- Locate the line mentioning src_demo.lua:16:3
            local lines = vim.api.nvim_buf_get_lines(c.buf, 0, -1, false)
            local target_row, target_col = 1, 0
            for idx, l in ipairs(lines) do
              local s = l:find('src_demo.lua:16:3', 1, true)
              if s then
                target_row = idx
                target_col = s
                break
              end
            end
            vim.api.nvim_win_set_cursor(win, { target_row, target_col })
            require('agent-nvim.chat.nav').goto_under_cursor({ fallback_symbol = false })
            local cur_buf = vim.api.nvim_get_current_buf()
            local cur_pos = vim.api.nvim_win_get_cursor(0)
            result = {
              file = vim.api.nvim_buf_get_name(cur_buf),
              line = cur_pos[1],
              col = cur_pos[2] + 1,
            }
            """,
        )
    )
    check.check("gf jumps from chat transcript to src_demo.lua", jump_file["file"].endswith("src_demo.lua"), jump_file)
    check.check("gf lands on exact line 16 col 3", jump_file["line"] == 16 and jump_file["col"] == 3, jump_file)

    jump_sym = json.loads(
        lua(
            client,
            """
            -- Go back to the chat transcript split and test gd on M.compute_magic_value
            local c = require('agent-nvim.chat.sessions').active()
            vim.api.nvim_set_current_win(require('agent-nvim.chat.sessions').window())
            local lines = vim.api.nvim_buf_get_lines(c.buf, 0, -1, false)
            local target_row, target_col = 1, 0
            for idx, l in ipairs(lines) do
              local s = l:find('compute_magic_value', 1, true)
              if s then
                target_row = idx
                target_col = s
                break
              end
            end
            vim.api.nvim_win_set_cursor(0, { target_row, target_col })
            require('agent-nvim.chat.nav').goto_symbol_under_cursor()
            local cur_buf = vim.api.nvim_get_current_buf()
            local cur_pos = vim.api.nvim_win_get_cursor(0)
            result = {
              file = vim.api.nvim_buf_get_name(cur_buf),
              line = cur_pos[1],
            }
            """,
        )
    )
    check.check("gd jumps to function M.compute_magic_value definition at line 15", jump_sym["file"].endswith("src_demo.lua") and jump_sym["line"] == 15, jump_sym)

    check.section("4. toggle hides the chat split & restores code focus without killing the chat")
    toggle_info = json.loads(
        lua(
            client,
            """
            local chat = require('agent-nvim.chat')
            local input = require('agent-nvim.chat.input')
            local c = require('agent-nvim.chat.sessions').active()
            -- Ensure chat is open first, then toggle closed
            chat.open()
            local open_vis = input.is_visible()
            chat.toggle()
            local closed_vis = input.is_visible()
            local restored_file = vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf())
            local still_valid = vim.api.nvim_buf_is_valid(c.buf)
            local split_closed = vim.fn.bufwinid(c.buf) == -1
            -- Toggle back open
            chat.toggle()
            local reopened_vis = input.is_visible()
            result = {
              open_vis = open_vis,
              closed_vis = closed_vis,
              restored_file = restored_file,
              still_valid = still_valid,
              split_closed = split_closed,
              reopened_vis = reopened_vis,
            }
            """,
        )
    )
    check.check("toggle closes bottom composer window", toggle_info["open_vis"] is True and toggle_info["closed_vis"] is False, toggle_info)
    check.check("toggle closes the transcript split", toggle_info["split_closed"] is True, toggle_info)
    check.check("toggle returns focus to the code buffer", toggle_info["restored_file"].endswith("src_demo.lua"), toggle_info)
    check.check("chat transcript stays valid while hidden", toggle_info["still_valid"] is True, toggle_info)
    check.check("second toggle re-opens chat workspace", toggle_info["reopened_vis"] is True, toggle_info)

    check.section("5. regression: wrapped multi-row & multi-line drafts never duplicate lines in composer")
    wrap_check = json.loads(
        lua(
            client,
            """
            local input = require('agent-nvim.chat.input')
            -- Clear terminal screen first (Ctrl-L) so scrollback only holds this test
            input.feed('\\f')

            -- Type 185 characters one character at a time (wraps across 3 rows of 80-col terminal!)
            local msg = string.rep('abcdefghij', 18) .. 'END_MARK'
            for i = 1, #msg do
              input.feed(msg:sub(i, i))
            end

            -- Move cursor left 95 chars (across wrap boundary!) and insert 'MID'
            for _ = 1, 95 do
              input.feed('\\27[D')
            end
            input.feed('MID')
            vim.wait(50, function() return false end)

            local tbuf = input.buffer()
            local raw_lines = vim.api.nvim_buf_get_lines(tbuf, 0, -1, false)
            -- Take lines from the active `[chat 1]` prompt downward (excluding earlier scrollback)
            local prompt_start_row = nil
            local prompt_occurrences = 0
            for idx, l in ipairs(raw_lines) do
              if l:find('%[chat 1', 1) then
                prompt_start_row = prompt_start_row or idx
                prompt_occurrences = prompt_occurrences + 1
              end
            end
            local active_rows = {}
            if prompt_start_row then
              for idx = prompt_start_row, #raw_lines do
                if vim.trim(raw_lines[idx]) ~= '' then
                  table.insert(active_rows, raw_lines[idx])
                end
              end
            end

            -- Now clear draft with Ctrl-C, type 3 hard-newline lines via Ctrl-J (\\n)
            input.feed('\\003')
            input.feed('first_hard_line\\nsecond_hard_line\\nthird_hard_line')
            vim.wait(50, function() return false end)
            local ml_lines = vim.api.nvim_buf_get_lines(tbuf, 0, -1, false)
            local ml_prompts = 0
            local has_all_three = false
            local joined_ml = table.concat(ml_lines, '\\n')
            if joined_ml:find('first_hard_line', 1, true)
              and joined_ml:find('second_hard_line', 1, true)
              and joined_ml:find('third_hard_line', 1, true) then
              has_all_three = true
            end
            for _, l in ipairs(ml_lines) do
              if l:find('%[chat 1', 1) then
                ml_prompts = ml_prompts + 1
              end
            end

            -- Clear draft with Ctrl-C
            input.feed('\\003')
            vim.wait(50, function() return false end)
            local cleared_lines = vim.api.nvim_buf_get_lines(tbuf, 0, -1, false)
            local cleared_active = {}
            local c_start = nil
            for idx, l in ipairs(cleared_lines) do
              if l:find('%[chat 1', 1) then
                c_start = c_start or idx
              end
            end
            if c_start then
              for idx = c_start, #cleared_lines do
                if vim.trim(cleared_lines[idx]) ~= '' then
                  table.insert(cleared_active, cleared_lines[idx])
                end
              end
            end

            result = {
              wrapped_row_count = #active_rows,
              prompt_occurrences = prompt_occurrences,
              non_blank = active_rows,
              has_mid_and_end = table.concat(active_rows, ''):find('MID', 1, true) ~= nil
                and table.concat(active_rows, ''):find('END_MARK', 1, true) ~= nil,
              ml_prompts = ml_prompts,
              has_all_three = has_all_three,
              cleared_nonblank = #cleared_active,
            }
            """,
        )
    )
    check.check("185-char wrapped message renders prompt prefix exactly ONCE (no duplication)", wrap_check["prompt_occurrences"] == 1, wrap_check)
    check.check("185-char wrapped message occupies exactly 3 terminal rows", wrap_check["wrapped_row_count"] == 3, wrap_check)
    check.check("mid-wrap cursor edit ('MID') and tail ('END_MARK') both intact", wrap_check["has_mid_and_end"] is True, wrap_check)
    check.check("3-line Ctrl-J multiline draft renders all 3 lines with 1 prompt", wrap_check["has_all_three"] is True and wrap_check["ml_prompts"] == 1, wrap_check)
    check.check("clearing multi-line draft erases all wrapped/continuation rows cleanly", wrap_check["cleared_nonblank"] == 1, wrap_check)

    check.section("6. regression: file/terminal/exec tools never clobber chat or composer windows")
    # Ensure chat + composer are the ONLY windows in this tab, focused on composer.
    prot_before = json.loads(
        lua(
            client,
            """
            local c = require('agent-nvim.chat.sessions').active()
            local input = require('agent-nvim.chat.input')
            local chat_win = vim.fn.bufwinid(c.buf)
            local term_win = input.window()
            -- Close any extra windows except chat_win and term_win
            for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
              if w ~= chat_win and w ~= term_win then
                pcall(vim.api.nvim_win_close, w, true)
              end
            end
            vim.api.nvim_set_current_win(term_win)
            result = { chat_win = chat_win, chat_buf = c.buf, term_win = term_win, term_buf = input.buffer() }
            """,
        )
    )

    # Now invoke buffer_open, terminal_open, nvim_exec, nvim_eval, option_get, and window_close on chat_win!
    client.tool("buffer_open", {"file": "src_demo.lua", "line": 15}, id=850)
    client.tool("terminal_open", {"command": "echo protected_ok"}, id=851)
    client.tool("nvim_exec", {"command": "setlocal filetype=lua"}, id=852)
    _, _, eval_name = client.tool("nvim_eval", {"expr": "expand('%:t')"}, id=853)
    _, _, opt_ft = client.tool("option_get", {"name": "filetype", "path": "src_demo.lua"}, id=854)
    _, _, close_err = client.tool("window_close", {"winid": prot_before["chat_win"]}, id=855)

    prot_after = json.loads(
        lua(
            client,
            """
            local cw = %d
            local tw = %d
            result = {
              chat_win_valid = vim.api.nvim_win_is_valid(cw),
              chat_win_buf = vim.api.nvim_win_is_valid(cw) and vim.api.nvim_win_get_buf(cw) or -1,
              term_win_valid = vim.api.nvim_win_is_valid(tw),
              term_win_buf = vim.api.nvim_win_is_valid(tw) and vim.api.nvim_win_get_buf(tw) or -1,
              cur_win = vim.api.nvim_get_current_win(),
            }
            """
            % (prot_before["chat_win"], prot_before["term_win"]),
        )
    )
    check.check("chat transcript window stayed intact with chat buffer", prot_after["chat_win_valid"] and prot_after["chat_win_buf"] == prot_before["chat_buf"], prot_after)
    check.check("composer terminal window stayed intact with composer buffer", prot_after["term_win_valid"] and prot_after["term_win_buf"] == prot_before["term_buf"], prot_after)
    check.check("focus remained in composer terminal window", prot_after["cur_win"] == prot_before["term_win"], prot_after)
    check.check("nvim_eval defaulted to code buffer (src_demo.lua), not terminal", text_of(eval_name) == "src_demo.lua", text_of(eval_name))
    check.check("option_get with explicit path returns lua (set via nvim_exec in code win)", "lua" in text_of(opt_ft), text_of(opt_ft))
    check.check("window_close refused to close protected chat window without force", result_of(close_err).get("isError") is True, close_err)

    check.section("7. progressive 3-level tool folds & user/agent message folds in transcript")
    fold_res = json.loads(
        lua(
            client,
            """
            local c = require('agent-nvim.chat.sessions').active()
            local ui = require('agent-nvim.chat.ui')
            ui.append_user_prompt(c, 'user_msg_line_1\\nuser_msg_line_2\\nuser_msg_line_3')
            ui.stream_text(c, 'agent_message_chunk', 'agent_prose_line_1\\nagent_prose_line_2\\nagent_prose_line_3', 'msg_fold_1')
            ui.end_stream(c)
            ui.render_tool_call(c, {
              toolCallId = 'fold_test_1',
              status = 'in_progress',
              title = 'lua_exec',
              rawInput = { code = 'local a = 1\\nreturn a + 2' },
            })
            ui.render_tool_call(c, {
              toolCallId = 'fold_test_1',
              status = 'completed',
              title = 'lua_exec',
              content = {
                { type = 'content', content = { type = 'text', text = 'line_one\\nline_two\\nline_three\\nline_four\\nline_five' } },
              },
            })
            local collapsed_text = table.concat(vim.api.nvim_buf_get_lines(c.buf, 0, -1, false), '\\n')
            local entry = c.tool_lines['fold_test_1']
            local cpos = vim.api.nvim_buf_get_extmark_by_id(c.buf, ui.NS, entry.call_mark, {})
            -- First za from the call line -> Level 1 (preview)
            ui.toggle_fold(c, cpos[1])
            local preview_text = table.concat(vim.api.nvim_buf_get_lines(c.buf, 0, -1, false), '\\n')
            -- Second za -> Level 2 (full params + full output)
            ui.toggle_fold(c, cpos[1])
            local full_text = table.concat(vim.api.nvim_buf_get_lines(c.buf, 0, -1, false), '\\n')
            -- Third za -> back to Level 0 (collapsed)
            ui.toggle_fold(c, cpos[1])
            local recollapsed_text = table.concat(vim.api.nvim_buf_get_lines(c.buf, 0, -1, false), '\\n')

            -- Collapse all (zM) should fold multi-line user & agent messages too
            ui.set_all_folds(c, false)
            local all_folded = table.concat(vim.api.nvim_buf_get_lines(c.buf, 0, -1, false), '\\n')
            -- Expand all (zR) should restore both messages and full tool output
            ui.set_all_folds(c, true)
            local all_expanded = table.concat(vim.api.nvim_buf_get_lines(c.buf, 0, -1, false), '\\n')

            result = {
              has_badge = collapsed_text:find('%[%+5L, za%]') ~= nil,
              hidden_when_collapsed = collapsed_text:find('line_five', 1, true) == nil,
              level1_preview = preview_text:find('%[preview,') ~= nil and preview_text:find('line_one', 1, true) ~= nil and preview_text:find('line_five', 1, true) == nil,
              level2_full_params_and_output = full_text:find('%[%-full, za%]') ~= nil and full_text:find('▸ params:', 1, true) ~= nil and full_text:find('return a %+ 2') ~= nil and full_text:find('line_five', 1, true) ~= nil,
              recollapsed = recollapsed_text:find('line_five', 1, true) == nil,
              messages_folded_on_zM = all_folded:find('user_msg_line_3', 1, true) == nil and all_folded:find('agent_prose_line_3', 1, true) == nil,
              messages_restored_on_zR = all_expanded:find('user_msg_line_3', 1, true) ~= nil and all_expanded:find('agent_prose_line_3', 1, true) ~= nil and all_expanded:find('line_five', 1, true) ~= nil,
            }
            """,
        )
    )
    check.check("tool result starts collapsed with [+5L, za] badge", fold_res["has_badge"] is True and fold_res["hidden_when_collapsed"] is True, fold_res)
    check.check("za from call line steps to Level 1 preview (2 lines + elision)", fold_res["level1_preview"] is True, fold_res)
    check.check("second za steps to Level 2 full params + full output", fold_res["level2_full_params_and_output"] is True, fold_res)
    check.check("third za collapses back to Level 0", fold_res["recollapsed"] is True, fold_res)
    check.check("zM folds multi-line user and agent messages", fold_res["messages_folded_on_zM"] is True, fold_res)
    check.check("zR restores user/agent messages and full tool output", fold_res["messages_restored_on_zR"] is True, fold_res)

    check.section("8. chat tabs: a second chat shares the split and the winbar switches between them")
    tabs = json.loads(
        lua(
            client,
            """
            local chat = require('agent-nvim.chat')
            local sessions = require('agent-nvim.chat.sessions')
            local first = sessions.active()
            local c2 = chat.new({
              spawn = { command = 'python3', args = { '-u', %s } },
              include_bridge = false,
              show = true,
            })
            local chat_wins = 0
            for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
              if vim.bo[vim.api.nvim_win_get_buf(w)].filetype == 'acpchat' then
                chat_wins = chat_wins + 1
              end
            end
            local win = sessions.window()
            local wb = vim.api.nvim_eval_statusline(vim.wo[win].winbar, { winid = win, use_winbar = true }).str
            local shows_second = vim.api.nvim_win_get_buf(win) == c2.buf
            _G.AgentNvimChatTabClick(tonumber(first.id), 1, 'l', '')
            vim.wait(500, function() return vim.api.nvim_win_get_buf(win) == first.buf end)
            local shows_first = vim.api.nvim_win_get_buf(win) == first.buf
            chat.switch(c2.id)
            chat.close()
            result = {
              chat_wins = chat_wins,
              winbar = wb,
              shows_second = shows_second,
              shows_first = shows_first,
            }
            """
            % json.dumps(FAKE_AGENT),
        )
    )
    check.check("second chat reuses the one transcript split", tabs["chat_wins"] == 1 and tabs["shows_second"] is True, tabs)
    check.check("winbar lists both chat tabs", "chat 1" in tabs["winbar"] and "chat 2" in tabs["winbar"], tabs)
    check.check("clicking a chat tab switches the split to that chat", tabs["shows_first"] is True, tabs)

    check.section("9. layout = 'main' keeps the listed transcript in the main window")
    main_layout = json.loads(
        lua(
            client,
            """
            local plugin = require('agent-nvim')
            local chat = require('agent-nvim.chat')
            chat.toggle()
            plugin.config.chat.layout = 'main'
            local c = chat.new({
              spawn = { command = 'python3', args = { '-u', %s } },
              include_bridge = false,
              show = true,
            })
            local win = vim.fn.bufwinid(c.buf)
            local code_win = vim.fn.bufwinid(vim.fn.bufnr(vim.fn.getcwd() .. '/src_demo.lua'))
            result = { listed = vim.bo[c.buf].buflisted, replaced_code = win ~= -1 and code_win == -1 }
            chat.close()
            plugin.config.chat.layout = 'split'
            """
            % json.dumps(FAKE_AGENT),
        )
    )
    check.check("main layout lists the transcript buffer", main_layout["listed"] is True, main_layout)
    check.check("main layout shows the transcript in the main window", main_layout["replaced_code"] is True, main_layout)

    lua(client, "require('agent-nvim.chat').close()")


if __name__ == "__main__":
    sys.exit(main(run))
