#!/usr/bin/env python3
"""ACP turn queueing, mid-turn steering, and manual cancellation pause/resume.

usage: acp_queue.py <base-url>
"""

import json
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))

from probe import main, result_of, text_of  # noqa: E402

FAKE_AGENT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "lib", "fake_acp_agent.py"))


def lua(client, code, id=700):
    status, _, body = client.tool("lua_exec", {"code": code, "verbose": True}, id=id)
    assert status == 200, (status, body)
    res = result_of(body)
    assert not res.get("isError"), body
    return text_of(body)


def wait_until(fn, timeout=6.0, step=0.05):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        last = fn()
        if last:
            return last
        time.sleep(step)
    return None


def get_transcript(client):
    return lua(
        client,
        """
        local c = require('agent-nvim.chat.sessions').active()
        if not c or not vim.api.nvim_buf_is_valid(c.buf) then
          result = ''
        else
          result = table.concat(vim.api.nvim_buf_get_lines(c.buf, 0, -1, false), '\\n')
        end
        """,
    )


def get_state(client):
    return json.loads(
        lua(
            client,
            """
            local c = require('agent-nvim.chat.sessions').active()
            result = {
              state = c and c.session and c.session:state() or 'none',
              busy = c and c.session and c.session:is_busy() or false,
              queued = c and c.pending_queue and #c.pending_queue or 0,
              paused = c and c.queue_paused or false,
            }
            """,
        )
    )


def run(client, check):
    check.section("1. spawn chat & pre-ready prompt auto-queue")
    lua(
        client,
        """
        local chat = require('agent-nvim.chat')
        chat.new({
          spawn = { command = 'python3', args = { '-u', %s } },
          include_bridge = false,
          show = true,
        })
        -- Send immediately before handshake even finishes!
        chat.send('first_startup_msg')
        """
        % json.dumps(FAKE_AGENT),
    )

    ok_first = wait_until(lambda: "ECHO: first_startup_msg" in get_transcript(client))
    check.check("pre-ready prompt queued during handshake and ran automatically", bool(ok_first), get_transcript(client))
    wait_until(lambda: not get_state(client)["busy"])

    check.section("2. queue follow-up while turn is streaming")
    lua(
        client,
        """
        local chat = require('agent-nvim.chat')
        chat.send('SLOW_turn_one')
        """,
    )
    wait_until(lambda: "chunk_1" in get_transcript(client))

    # Queue two follow-up messages while SLOW_turn_one is streaming, then pop one
    popped = lua(
        client,
        """
        local chat = require('agent-nvim.chat')
        chat.send('queued_after_slow')
        chat.send('to_be_popped')
        result = chat.pop_queue()
        """,
    )
    check.check("pop_queue returns the last queued message", popped == "to_be_popped", popped)

    mid_transcript = get_transcript(client)
    check.check("queued badge rendered in transcript while streaming", "[queued #1] queued_after_slow" in mid_transcript, mid_transcript)

    ok_queued = wait_until(lambda: "ECHO: queued_after_slow" in get_transcript(client), timeout=6.0)
    check.check("queued prompt dispatched automatically once slow turn finished", bool(ok_queued), get_transcript(client))
    wait_until(lambda: not get_state(client)["busy"])
    check.check("queued badge cleared after promotion", "[queued #1]" not in get_transcript(client), get_transcript(client))

    check.section("3. mid-turn steering interrupts active turn and runs ahead of regular queue")
    lua(
        client,
        """
        local chat = require('agent-nvim.chat')
        chat.send('SLOW_turn_two')
        """,
    )
    wait_until(lambda: get_transcript(client).count("chunk_1") >= 2)

    lua(
        client,
        """
        local chat = require('agent-nvim.chat')
        chat.send('later_queued_task')
        chat.steer('STEER_NOW_TASK')
        """,
    )

    ok_both = wait_until(
        lambda: "ECHO: STEER_NOW_TASK" in get_transcript(client) and "ECHO: later_queued_task" in get_transcript(client),
        timeout=5.0,
    )
    transcript = get_transcript(client)
    check.check("both steering turn and queued follow-up completed", bool(ok_both), transcript)
    check.check("in-flight slow turn was interrupted for steering", "[turn interrupted for steering]" in transcript, transcript)
    steer_pos = transcript.find("ECHO: STEER_NOW_TASK")
    later_pos = transcript.find("ECHO: later_queued_task")
    check.check("steering message executed BEFORE normal queued message", 0 < steer_pos < later_pos, (steer_pos, later_pos))

    check.section("4. manual cancel pauses remaining queue until resumed or cleared")
    wait_until(lambda: not get_state(client)["busy"])
    lua(
        client,
        """
        local chat = require('agent-nvim.chat')
        chat.send('SLOW_turn_three')
        """,
    )
    wait_until(lambda: get_transcript(client).count("chunk_1") >= 3)
    lua(
        client,
        """
        local chat = require('agent-nvim.chat')
        chat.send('paused_after_cancel')
        chat.cancel()
        """,
    )
    wait_until(lambda: not get_state(client)["busy"])
    st = get_state(client)
    check.check("manual cancel pauses queue instead of auto-firing next turn", st["paused"] is True and st["queued"] == 1, st)
    check.check("paused item did not execute yet", "ECHO: paused_after_cancel" not in get_transcript(client))

    lua(client, "require('agent-nvim.chat').resume_queue()")
    ok_resumed = wait_until(lambda: "ECHO: paused_after_cancel" in get_transcript(client))
    check.check("resume_queue dispatches the paused prompt", bool(ok_resumed), get_transcript(client))

    check.section("5. default agent-nvim system prompt & live nvim-context injected before turn")
    wait_until(lambda: not get_state(client)["busy"])
    # Open a real code buffer with a diagnostic so live_context captures both buffer + diagnostics!
    lua(
        client,
        """
        local p = vim.fn.getcwd() .. '/ctx_probe.lua'
        local fh = assert(io.open(p, 'w'))
        fh:write('local function greet()\\n  return "hi"\\nend\\n')
        fh:close()
        local b = require('agent-nvim.buffer_io').ensure_buffer(p)
        local w = require('agent-nvim.util').ensure_code_window(b, { focus = false })
        vim.api.nvim_win_set_buf(w, b)
        vim.api.nvim_win_set_cursor(w, { 2, 2 })
        local ns = vim.api.nvim_create_namespace('live_ctx_diag')
        vim.diagnostic.set(ns, b, { { lnum = 1, col = 2, message = 'probe_warn', severity = vim.diagnostic.severity.WARN, source = 'probe' } })
        """,
    )
    lua(client, "require('agent-nvim.chat').send('DUMP_SYS_PROMPT')")
    ok_sp = wait_until(lambda: "SYSPROMPT:" in get_transcript(client))
    transcript_sp = get_transcript(client)
    check.check("default agent-nvim system prompt was appended via ACP", bool(ok_sp) and '"agent-nvim"' in transcript_sp and "Neovim Host Environment" in transcript_sp, transcript_sp[-400:])
    check.check("live nvim-context key was injected separately with active buffer and diagnostics", '"nvim-context"' in transcript_sp and "ctx_probe.lua" in transcript_sp and "probe_warn" in transcript_sp, transcript_sp[-500:])

    check.section("6. shared ACP connection multiplexes multiple chat tabs and assist one-shots on one PID")
    wait_until(lambda: not get_state(client)["busy"])
    lua(client, "require('agent-nvim.chat').send('DUMP_PID')")
    wait_until(lambda: "SID:fake-sess-1" in get_transcript(client))
    t1 = get_transcript(client)
    pid1 = [tok for tok in t1.split() if tok.startswith("PID:")][-1]

    # Open a second chat session with the exact same spawn config -> must reuse same PID!
    lua(
        client,
        """
        local chat = require('agent-nvim.chat')
        chat.new({
          spawn = { command = 'python3', args = { '-u', %s } },
          include_bridge = false,
          show = true,
        })
        chat.send('DUMP_PID')
        """
        % json.dumps(FAKE_AGENT),
    )
    ok_s2 = wait_until(lambda: "SID:fake-sess-2" in get_transcript(client))
    t2 = get_transcript(client)
    pid2 = [tok for tok in t2.split() if tok.startswith("PID:")][-1] if ok_s2 else ""
    check.check("second chat tab got its own sessionId on the SAME pooled PID", bool(ok_s2) and pid2 == pid1, (pid1, pid2))
    check.check("chat 1 output did not leak into chat 2 transcript", "first_startup_msg" not in t2)

    pool_count = int(lua(client, "result = tostring(#require('agent-nvim.acp.pool').list())"))
    check.check("pool holds exactly 1 shared ACP connection", pool_count == 1, pool_count)

    # Fire an assist_backend one-shot on the same spawn config -> must also reuse the same PID!
    lua(
        client,
        """
        local plugin = require('agent-nvim')
        plugin.config.acp.command = 'python3'
        plugin.config.acp.args = { '-u', %s }
        _G._assist_out = nil
        require('agent-nvim.assist_backend').send('CUSTOM_ASSIST_SYS', 'DUMP_PID', function(text, err)
          _G._assist_out = err and ('ERR:' .. tostring(err)) or tostring(text)
        end)
        """
        % json.dumps(FAKE_AGENT),
    )
    assist_out = wait_until(
        lambda: (lambda v: v if v and v != "PENDING" else None)(lua(client, "result = _G._assist_out or 'PENDING'"))
    )
    check.check("assist one-shot multiplexed onto the SAME pooled PID", pid1 in (assist_out or "") and "SID:fake-sess-3" in (assist_out or ""), (pid1, assist_out))

    # Closing chat 2 sends session/close without killing the shared process -> chat 1 still works!
    lua(client, "require('agent-nvim.chat').close()")
    lua(client, "require('agent-nvim.chat').send('still_alive_on_chat1')")
    ok_c1 = wait_until(lambda: "ECHO: still_alive_on_chat1" in get_transcript(client))
    check.check("chat 1 continues working after chat 2 closes", bool(ok_c1))

    lua(client, "require('agent-nvim.chat').close(); require('agent-nvim.acp.pool').shutdown_all({ sync = true })")


if __name__ == "__main__":
    sys.exit(main(run))
