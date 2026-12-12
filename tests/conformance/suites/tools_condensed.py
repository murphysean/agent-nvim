#!/usr/bin/env python3
"""Condensed tool output defaults and explicit range/limit/verbose overrides.

usage: tools_condensed.py <base-url>
"""

import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))

from probe import main, result_of, text_of  # noqa: E402

WORKSPACE = os.environ.get("AGENT_NVIM_CONFORMANCE_WORKSPACE") or os.getcwd()


def call_tool(client, name, args=None, id=600):
    status, _, body = client.tool(name, args or {}, id=id)
    assert status == 200, (status, body)
    res = result_of(body)
    assert not res.get("isError"), (name, body)
    return text_of(body)


def run(client, check):
    call_tool(client, "lua_exec", {"code": "require('agent-nvim').config.review_edits = false"})

    check.section("1. read_file & buffer_get_content default line cap + overrides")
    big_path = os.path.join(WORKSPACE, "big_file.lua")
    with open(big_path, "w") as fh:
        for i in range(1, 251):
            fh.write("-- line_%03d\n" % i)

    default_out = call_tool(client, "read_file", {"path": "big_file.lua"}, id=1)
    check.check("default read_file shows 1-100 of 250 header", "big_file.lua:1-100 of 250" in default_out, default_out.splitlines()[:3])
    check.check("default read_file contains line 100", "100: -- line_100" in default_out)
    check.check("default read_file omits line 101", "101: -- line_101" not in default_out)
    check.check("default read_file includes remaining-lines hint", "150 more lines" in default_out)

    # Explicit larger end_line overrides the default cap
    range_out = call_tool(client, "read_file", {"path": "big_file.lua", "start_line": 50, "end_line": 210}, id=2)
    check.check("explicit end_line overrides default 100-line cap", "big_file.lua:50-210 of 250" in range_out, range_out.splitlines()[:2])
    check.check("explicit range includes line 210", "210: -- line_210" in range_out)
    check.check("explicit range stops at 210", "211: -- line_211" not in range_out)

    # Configurable read_limit
    call_tool(client, "lua_exec", {"code": "require('agent-nvim').config.tools.read_limit = 25"})
    cfg_out = call_tool(client, "buffer_get_content", {"file": "big_file.lua"}, id=3)
    check.check("configurable read_limit=25 honored", "big_file.lua:1-25 of 250" in cfg_out, cfg_out.splitlines()[:2])
    call_tool(client, "lua_exec", {"code": "require('agent-nvim').config.tools.read_limit = 100"})

    # verbose=true returns full file
    full_out = call_tool(client, "read_file", {"path": "big_file.lua", "verbose": True}, id=4)
    check.check("verbose=true reads all 250 lines", "big_file.lua:1-250 of 250" in full_out and "250: -- line_250" in full_out)

    check.section("2. search_files & search condensed caps + line clipping")
    many_matches = os.path.join(WORKSPACE, "many_matches.txt")
    long_tail = "X" * 300
    with open(many_matches, "w") as fh:
        for i in range(1, 85):
            fh.write("NEEDLE_TOKEN item=%d %s\n" % (i, long_tail))

    sf_out = call_tool(client, "search_files", {"pattern": "NEEDLE_TOKEN"}, id=5)
    sf_lines = sf_out.splitlines()
    check.check("search_files caps at default 50 matches + 1 summary line", len(sf_lines) == 51, len(sf_lines))
    check.check("search_files clips long lines by default", len(sf_lines[0]) < 220 and sf_lines[0].endswith("…"), len(sf_lines[0]))
    check.check("search_files footer notes remaining matches", "34 more of 84" in sf_lines[-1], sf_lines[-1])

    sf_verbose = call_tool(client, "search_files", {"pattern": "NEEDLE_TOKEN", "verbose": True}, id=6)
    check.check("search_files verbose=true returns all 84 unclipped lines", len(sf_verbose.splitlines()) == 84 and long_tail in sf_verbose.splitlines()[0])

    check.section("3. list_files condensed plain text vs verbose sizes")
    subdir = os.path.join(WORKSPACE, "list_dir")
    os.makedirs(subdir, exist_ok=True)
    for i in range(1, 15):
        with open(os.path.join(subdir, "f_%02d.txt" % i), "w") as fh:
            fh.write("hello")

    lf_short = call_tool(client, "list_files", {"path": "list_dir", "limit": 5}, id=7)
    check.check("list_files plain format without JSON noise", not lf_short.startswith("{") and "list_dir/f_01.txt" in lf_short, lf_short)
    check.check("list_files honors limit=5", "9 more of 14" in lf_short, lf_short)

    lf_verbose = call_tool(client, "list_files", {"path": "list_dir", "verbose": True}, id=8)
    check.check("list_files verbose=true includes byte sizes and all items", "(5B)" in lf_verbose and len(lf_verbose.splitlines()) == 14, lf_verbose)

    check.section("4. run & nvim_exec head+tail truncation")
    run_out = call_tool(client, "run", {"command": "seq 1 200"}, id=9)
    check.check("run starts with plain exit code", run_out.startswith("exit 0\n"), run_out.splitlines()[:3])
    check.check("run preserves head and tail while omitting middle", "\n1\n" in ("\n" + run_out) and run_out.endswith("\n200") and "lines omitted" in run_out)

    run_full = call_tool(client, "run", {"command": "seq 1 200", "verbose": True}, id=10)
    check.check("run verbose=true returns all 200 lines", "lines omitted" not in run_full and len(run_full.splitlines()) == 201)

    check.section("5. diagnostics, keymap_list, user_command_list, nvim_info, terminal_read")
    call_tool(
        client,
        "lua_exec",
        {
            "code": """
            local b = require('agent-nvim.buffer_io').ensure_buffer(vim.fn.getcwd() .. '/big_file.lua')
            local ns = vim.api.nvim_create_namespace('cond_diag')
            local diags = {}
            for i = 1, 65 do
              table.insert(diags, { lnum = i, col = 2, message = 'err_' .. i, severity = vim.diagnostic.severity.ERROR, source = 'probe' })
            end
            vim.diagnostic.set(ns, b, diags)
            """
        },
    )
    diag_out = call_tool(client, "diagnostics", {"path": "big_file.lua"}, id=11)
    check.check("diagnostics emits compact summary header + capped items", "65E 0W 0I 0H (65 total)" in diag_out and "15 more of 65" in diag_out, diag_out.splitlines()[:3])

    cmd_filtered = call_tool(client, "user_command_list", {"filter": "AcpChat"}, id=12)
    check.check("user_command_list supports filter in condensed format", ":AcpChat " in cmd_filtered and not cmd_filtered.startswith("["), cmd_filtered)

    km_filtered = call_tool(client, "keymap_list", {"filter": "acp-chat"}, id=13)
    check.check("keymap_list supports filter in condensed format", "acp-chat" in km_filtered, km_filtered)

    info_short = call_tool(client, "nvim_info", {}, id=14)
    check.check("nvim_info is a single condensed summary line by default", len(info_short.splitlines()) == 1 and "Neovim " in info_short, info_short)

    term_opened = call_tool(client, "terminal_open", {"command": "printf 'alpha_line\\nbeta_line\\n'"}, id=15)
    check.check("terminal_open returns concise summary", "Opened terminal buf #" in term_opened, term_opened)
    term_buf = int(term_opened.split("#")[1].split()[0])
    term_wait = call_tool(client, "terminal_wait", {"buffer": term_buf, "timeout": 5000}, id=16)
    check.check("terminal_wait waits for exit and returns exit status + lines", "[exited 0]" in term_wait and "alpha_line" in term_wait and "beta_line" in term_wait, term_wait)
    term_read = call_tool(client, "terminal_read", {"buffer": term_buf}, id=17)
    check.check("terminal_read includes exit status", "[exited 0]" in term_read and "beta_line" in term_read, term_read)

    check.section("6. search regex very-magic default & lsp_goto_definition whitespace hint")
    regex_path = os.path.join(WORKSPACE, "regex_demo.rs")
    with open(regex_path, "w") as fh:
        fh.write("fn alpha() {}\nfn beta() {}\n    fn gamma() {}\n")
    rx_out = call_tool(client, "search", {"file": "regex_demo.rs", "pattern": "fn (alpha|gamma)", "regex": True}, id=18)
    check.check("search regex=true defaults to very-magic so | and () work", "1: fn alpha()" in rx_out and "3: fn gamma()" in rx_out and "beta" not in rx_out, rx_out)

    def_hint = call_tool(client, "lsp_goto_definition", {"path": "regex_demo.rs", "line": 3, "column": 1}, id=19)
    check.check("lsp_goto_definition on whitespace hints nearby symbols", "No symbol at regex_demo.rs:3:1" in def_hint and "'fn' at col 5" in def_hint, def_hint)


if __name__ == "__main__":
    sys.exit(main(run))
