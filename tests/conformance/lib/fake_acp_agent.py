#!/usr/bin/env python3
"""Minimal deterministic multi-session ACP stdio agent for conformance tests.

Supports multiple concurrent `session/new` sessions over one stdio process:
  - initialize -> protocolVersion=1, sessionCapabilities.close={}, _meta.goose={}
  - session/new -> unique incrementing sessionId ("fake-sess-1", "fake-sess-2", ...)
  - session/close -> removes session state
  - _goose/unstable/session/system-prompt/set -> records per-session prompts
  - session/prompt ->
      * "DUMP_SYS_PROMPT": echoes this session's recorded system prompts
      * "DUMP_PID": echoes "PID:<pid> SID:<sessionId>"
      * contains "SLOW": streams chunks every 60ms, aborting on per-session `session/cancel`
      * otherwise: streams "ECHO: <text>" and finishes with stopReason="end_turn"
"""

import json
import os
import sys
import threading
import time

write_lock = threading.Lock()
next_sid = 1
cancel_events = {}
system_prompts = {}
closed_sessions = []


def send(obj):
    line = json.dumps(obj) + "\n"
    with write_lock:
        sys.stdout.write(line)
        sys.stdout.flush()


def handle_prompt(req_id, params):
    sess_id = params.get("sessionId", "fake-sess-1")
    blocks = params.get("prompt") or []
    text = " ".join(b.get("text", "") for b in blocks if isinstance(b, dict))
    ev = cancel_events.setdefault(sess_id, threading.Event())
    ev.clear()

    if "DUMP_SYS_PROMPT" in text:
        body = json.dumps(system_prompts.get(sess_id, {}))
        send(
            {
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sess_id,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "messageId": "msg-%s" % req_id,
                        "content": {"type": "text", "text": "SYSPROMPT: " + body},
                    },
                },
            }
        )
        time.sleep(0.02)
        send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        return

    if "DUMP_PID" in text:
        send(
            {
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sess_id,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "messageId": "msg-%s" % req_id,
                        "content": {"type": "text", "text": "PID:%d SID:%s CLOSED:%d" % (os.getpid(), sess_id, len(closed_sessions))},
                    },
                },
            }
        )
        time.sleep(0.02)
        send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        return

    if "SLOW" in text:
        for step in range(1, 25):
            if ev.is_set():
                send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "cancelled"}})
                return
            send(
                {
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": sess_id,
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "messageId": "msg-%s" % req_id,
                            "content": {"type": "text", "text": "chunk_%d " % step},
                        },
                    },
                }
            )
            time.sleep(0.06)
        send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
    else:
        send(
            {
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sess_id,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "messageId": "msg-%s" % req_id,
                        "content": {"type": "text", "text": "ECHO: " + text},
                    },
                },
            }
        )
        time.sleep(0.03)
        send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})


def main():
    global next_sid
    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        msg = json.loads(raw)
        method = msg.get("method")
        req_id = msg.get("id")
        params = msg.get("params") or {}

        if method == "initialize":
            send(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "protocolVersion": 1,
                        "agentCapabilities": {
                            "sessionCapabilities": {"close": {}},
                            "_meta": {"goose": {}},
                        },
                        "agentInfo": {"name": "goose-fake", "version": "1.0"},
                    },
                }
            )
        elif method == "session/new":
            sid = "fake-sess-%d" % next_sid
            next_sid += 1
            cancel_events[sid] = threading.Event()
            system_prompts[sid] = {}
            send({"jsonrpc": "2.0", "id": req_id, "result": {"sessionId": sid}})
        elif method == "session/close":
            sid = params.get("sessionId")
            if sid:
                closed_sessions.append(sid)
                cancel_events.pop(sid, None)
                system_prompts.pop(sid, None)
            send({"jsonrpc": "2.0", "id": req_id, "result": {}})
        elif method == "_goose/unstable/session/system-prompt/set":
            sid = params.get("sessionId", "fake-sess-1")
            mode = params.get("mode", "append")
            key = params.get("key") or "__set__"
            system_prompts.setdefault(sid, {})[key] = {"mode": mode, "text": params.get("text", "")}
            send({"jsonrpc": "2.0", "id": req_id, "result": {}})
        elif method == "session/prompt":
            t = threading.Thread(target=handle_prompt, args=(req_id, params), daemon=True)
            t.start()
        elif method == "session/cancel":
            sid = params.get("sessionId")
            if sid and sid in cancel_events:
                cancel_events[sid].set()
        elif req_id is not None:
            send({"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": "unknown"}})


if __name__ == "__main__":
    main()
