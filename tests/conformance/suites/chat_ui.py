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
    status, _, body = client.tool("lua_exec", {"code": code, "verbose": True}, id=id)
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

    check.section("1. dual-window workspace layout (listed read-only transcript + bottom terminal composer)")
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
            result = {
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
    check.check("transcript buffer is buflisted (shows in tabufline/:ls)", layout["chat_listed"] is True, layout)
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
            -- Switch main window back to chat buffer and test gd on M.compute_magic_value
            local c = require('agent-nvim.chat.sessions').active()
            vim.api.nvim_set_current_buf(c.buf)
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

    check.section("4. toggle hides composer & restores code buffer without killing listed chat tab")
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
            local still_listed = vim.api.nvim_buf_is_valid(c.buf) and vim.bo[c.buf].buflisted
            -- Toggle back open
            chat.toggle()
            local reopened_vis = input.is_visible()
            result = {
              open_vis = open_vis,
              closed_vis = closed_vis,
              restored_file = restored_file,
              still_listed = still_listed,
              reopened_vis = reopened_vis,
            }
            """,
        )
    )
    check.check("toggle closes bottom composer window", toggle_info["open_vis"] is True and toggle_info["closed_vis"] is False, toggle_info)
    check.check("toggle restores previous code buffer in main window", toggle_info["restored_file"].endswith("src_demo.lua"), toggle_info)
    check.check("chat transcript stays valid and listed while hidden", toggle_info["still_listed"] is True, toggle_info)
    check.check("second toggle re-opens chat workspace", toggle_info["reopened_vis"] is True, toggle_info)

    lua(client, "require('agent-nvim.chat').close()")


if __name__ == "__main__":
    sys.exit(main(run))
