#!/usr/bin/env python3
"""Buffer-first I/O, unsaved buffer handling, surgical splicing, and focus safety.

usage: tools_buffers.py <base-url>
"""

import json
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))

from probe import main, result_of, text_of  # noqa: E402

WORKSPACE = os.environ.get("AGENT_NVIM_CONFORMANCE_WORKSPACE") or os.getcwd()


def lua(client, code, id=500):
    status, _, body = client.tool("lua_exec", {"code": code, "context": "current"}, id=id)
    assert status == 200, (status, body)
    res = result_of(body)
    assert not res.get("isError"), body
    return text_of(body)


def run(client, check):
    # Disable edit review prompts so we can test direct tool execution.
    lua(client, "require('agent-nvim').config.review_edits = false")

    check.section("1. auto-open into listed buffer on read_file")
    disk_file = os.path.join(WORKSPACE, "auto_open.lua")
    with open(disk_file, "w") as fh:
        fh.write("local a = 1\nlocal b = 2\n")

    status, _, body = client.tool("read_file", {"path": "auto_open.lua"}, id=1)
    check.check("read_file succeeds", status == 200 and not result_of(body).get("isError"), body)
    check.check("read_file returns lines", "local a = 1" in text_of(body), text_of(body))

    buf_info = json.loads(
        lua(
            client,
            """
            local b = require('agent-nvim.buffer_io').find_open_buffer('auto_open.lua')
            result = {
              found = b ~= nil,
              loaded = b and vim.api.nvim_buf_is_loaded(b) or false,
              listed = b and vim.bo[b].buflisted or false,
              ft = b and vim.bo[b].filetype or '',
            }
            """,
        )
    )
    check.check("read_file opened a Neovim buffer", buf_info["found"] and buf_info["loaded"], buf_info)
    check.check("auto-opened buffer is buflisted by default", buf_info["listed"] is True, buf_info)
    check.check("filetype detected on auto-opened buffer", buf_info["ft"] == "lua", buf_info)

    check.section("2. configurable buflisted = false")
    unlisted_file = os.path.join(WORKSPACE, "unlisted_open.lua")
    with open(unlisted_file, "w") as fh:
        fh.write("return true\n")
    lua(client, "require('agent-nvim').config.tools.buflisted = false")
    client.tool("read_file", {"path": "unlisted_open.lua"}, id=2)
    unlisted_info = json.loads(
        lua(
            client,
            """
            local b = require('agent-nvim.buffer_io').find_open_buffer('unlisted_open.lua')
            require('agent-nvim').config.tools.buflisted = true
            result = { found = b ~= nil, listed = b and vim.bo[b].buflisted }
            """,
        )
    )
    check.check("buflisted=false respected for newly opened buffer", unlisted_info["found"] and unlisted_info["listed"] is False, unlisted_info)

    check.section("3. read_file prefers live modified buffer over stale disk")
    lua(
        client,
        """
        local b = require('agent-nvim.buffer_io').find_open_buffer('auto_open.lua')
        vim.api.nvim_buf_set_lines(b, 0, -1, false, { 'local a = 999 -- unsaved in buffer', 'local b = 2' })
        """,
    )
    # Disk still has `local a = 1`.
    with open(disk_file) as fh:
        assert "local a = 1" in fh.read()

    _, _, mod_read = client.tool("read_file", {"path": "auto_open.lua"}, id=3)
    check.check("read_file returns live unsaved buffer text", "local a = 999 -- unsaved in buffer" in text_of(mod_read), text_of(mod_read))

    check.section("4. unsaved brand-new buffer (not on disk yet)")
    lua(
        client,
        """
        vim.cmd('edit ' .. vim.fn.fnameescape(vim.fn.getcwd() .. '/brand_new_unsaved.lua'))
        local b = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(b, 0, -1, false, { 'local M = {}', 'M.magic = 42', 'return M' })
        """,
    )
    assert not os.path.exists(os.path.join(WORKSPACE, "brand_new_unsaved.lua"))

    _, _, new_read = client.tool("read_file", {"path": "brand_new_unsaved.lua"}, id=4)
    check.check("read_file works on unsaved new buffer", not result_of(new_read).get("isError") and "M.magic = 42" in text_of(new_read), new_read)

    _, _, new_edit = client.tool(
        "edit_file",
        {"path": "brand_new_unsaved.lua", "old_string": "M.magic = 42", "new_string": "M.magic = 77"},
        id=5,
    )
    check.check("edit_file works on unsaved new buffer", not result_of(new_edit).get("isError"), new_edit)
    check.check("unsaved new buffer is not forced onto disk by default", not os.path.exists(os.path.join(WORKSPACE, "brand_new_unsaved.lua")))

    _, _, new_read2 = client.tool("read_file", {"path": "brand_new_unsaved.lua"}, id=6)
    check.check("unsaved buffer holds edited content", "M.magic = 77" in text_of(new_read2), text_of(new_read2))

    check.section("5. surgical splicing preserves extmarks outside edited hunk")
    ext_check = json.loads(
        lua(
            client,
            """
            local b = require('agent-nvim.buffer_io').find_open_buffer('brand_new_unsaved.lua')
            vim.api.nvim_buf_set_lines(b, 0, -1, false, { 'line1', 'line2', 'target_old', 'line4', 'line5' })
            local ns = vim.api.nvim_create_namespace('splice_probe')
            local top_id = vim.api.nvim_buf_set_extmark(b, ns, 0, 2, {})
            local bot_id = vim.api.nvim_buf_set_extmark(b, ns, 4, 3, {})
            result = { buf = b, ns = ns, top_id = top_id, bot_id = bot_id }
            """,
        )
    )
    _, _, spliced = client.tool(
        "edit_file",
        {"path": "brand_new_unsaved.lua", "old_string": "target_old", "new_string": "rep_a\nrep_b"},
        id=7,
    )
    check.check("multi-line splice succeeded", not result_of(spliced).get("isError"), spliced)
    marks_after = json.loads(
        lua(
            client,
            """
            local b = %d
            local ns = %d
            local top = vim.api.nvim_buf_get_extmark_by_id(b, ns, %d, {})
            local bot = vim.api.nvim_buf_get_extmark_by_id(b, ns, %d, {})
            result = { top = top, bot = bot, lines = vim.api.nvim_buf_get_lines(b, 0, -1, false) }
            """
            % (ext_check["buf"], ext_check["ns"], ext_check["top_id"], ext_check["bot_id"]),
        )
    )
    check.check("top extmark preserved at (0, 2)", marks_after["top"] == [0, 2], marks_after)
    check.check("bottom extmark shifted cleanly to (5, 3) with col preserved", marks_after["bot"] == [5, 3], marks_after)

    check.section("6. search_files overlays modified & unsaved buffers over disk")
    search_disk = os.path.join(WORKSPACE, "search_target.txt")
    with open(search_disk, "w") as fh:
        fh.write("STALE_TOKEN_ON_DISK\nkeep_line\n")
    lua(
        client,
        """
        local b = require('agent-nvim.buffer_io').ensure_buffer(vim.fn.getcwd() .. '/search_target.txt')
        vim.api.nvim_buf_set_lines(b, 0, -1, false, { 'LIVE_TOKEN_IN_BUFFER', 'keep_line' })
        """,
    )
    _, _, hit_live = client.tool("search_files", {"pattern": "LIVE_TOKEN_IN_BUFFER"}, id=8)
    check.check("search_files finds unsaved text in modified buffer", "search_target.txt" in text_of(hit_live), text_of(hit_live))

    _, _, hit_stale = client.tool("search_files", {"pattern": "STALE_TOKEN_ON_DISK"}, id=9)
    check.check("search_files suppresses overwritten stale disk line", "search_target.txt" not in text_of(hit_stale), text_of(hit_stale))

    _, _, hit_unsaved = client.tool("search_files", {"pattern": "rep_b"}, id=10)
    check.check("search_files finds text in brand-new unsaved buffer", "brand_new_unsaved.lua" in text_of(hit_unsaved), text_of(hit_unsaved))

    check.section("7. focus safety when user cursor is in terminal/chat window")
    focus_setup = json.loads(
        lua(
            client,
            """
            -- Open code window on auto_open.lua at line 2, col 3 (0-indexed 2)
            vim.cmd('only')
            vim.cmd('edit ' .. vim.fn.fnameescape(vim.fn.getcwd() .. '/auto_open.lua'))
            local code_win = vim.api.nvim_get_current_win()
            local code_buf = vim.api.nvim_get_current_buf()
            vim.api.nvim_win_set_cursor(code_win, { 2, 2 })
            require('agent-nvim.util').setup_tracking()

            -- Open a bottom terminal split and focus it (simulating typing in chat terminal)
            vim.cmd('botright 8split')
            local term_buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_win_set_buf(0, term_buf)
            vim.fn.termopen({ 'cat' })
            local term_win = vim.api.nvim_get_current_win()
            result = { code_win = code_win, code_buf = code_buf, term_win = term_win, term_buf = term_buf }
            """,
        )
    )

    _, _, cur_res = client.tool("cursor_get", {}, id=11)
    check.check("cursor_get targets tracked code buffer, not terminal", "auto_open.lua" in text_of(cur_res), text_of(cur_res))

    _, _, search_res = client.tool("search", {"pattern": "local b"}, id=12)
    check.check("buffer search targets tracked code buffer, not terminal", "local b = 2" in text_of(search_res), text_of(search_res))

    _, _, _ = client.tool("cursor_set", {"line": 1, "column": 1}, id=13)
    _, _, _ = client.tool("buffer_open", {"file": "search_target.txt", "line": 2}, id=14)

    after_focus = json.loads(
        lua(
            client,
            """
            local cur_win = vim.api.nvim_get_current_win()
            local code_win_buf = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(%d))
            local code_cursor = vim.api.nvim_win_get_cursor(%d)
            pcall(vim.api.nvim_buf_delete, %d, { force = true })
            result = { cur_win = cur_win, code_win_buf = code_win_buf, code_cursor = code_cursor }
            """
            % (focus_setup["code_win"], focus_setup["code_win"], focus_setup["term_buf"]),
        )
    )
    check.check("current window remained the terminal window (no focus steal!)", after_focus["cur_win"] == focus_setup["term_win"], after_focus)
    check.check("buffer_open updated the code window to search_target.txt", after_focus["code_win_buf"].endswith("search_target.txt"), after_focus)
    check.check("buffer_open positioned cursor in code window at line 2", after_focus["code_cursor"][0] == 2, after_focus)


if __name__ == "__main__":
    sys.exit(main(run))
