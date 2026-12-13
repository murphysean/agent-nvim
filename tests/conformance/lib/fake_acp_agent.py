#!/usr/bin/env python3
"""Minimal deterministic ACP stdio agent for testing turn queueing and steering.

Speaks newline-delimited JSON-RPC 2.0 on stdin/stdout:
  - initialize -> protocolVersion=1
  - session/new -> sessionId="fake-sess-1"
  - session/prompt ->
      * if prompt contains "SLOW": streams chunks every 80ms up to ~1.6s,
        aborting early with stopReason="cancelled" if `session/cancel` arrives.
      * otherwise: streams 2 chunks quickly and finishes with stopReason="end_turn".
"""

import json
import sys
import threading
import time

write_lock = threading.Lock()
cancel_event = threading.Event()
system_prompts = {}


def send(obj):
    line = json.dumps(obj) + "\n"
    with write_lock:
        sys.stdout.write(line)
        sys.stdout.flush()


def handle_prompt(req_id, params):
    sess_id = params.get("sessionId", "fake-sess-1")
    blocks = params.get("prompt") or []
    text = " ".join(b.get("text", "") for b in blocks if isinstance(b, dict))
    cancel_event.clear()

    if "DUMP_SYS_PROMPT" in text:
        body = json.dumps(system_prompts)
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

    if "SLOW" in text:
        for step in range(1, 25):
            if cancel_event.is_set():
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
                        "agentCapabilities": {"_meta": {"goose": {}}},
                        "agentInfo": {"name": "goose-fake", "version": "1.0"},
                    },
                }
            )
        elif method == "session/new":
            send({"jsonrpc": "2.0", "id": req_id, "result": {"sessionId": "fake-sess-1"}})
        elif method == "_goose/unstable/session/system-prompt/set":
            mode = params.get("mode", "append")
            key = params.get("key") or "__set__"
            system_prompts[key] = {"mode": mode, "text": params.get("text", "")}
            send({"jsonrpc": "2.0", "id": req_id, "result": {}})
        elif method == "session/prompt":
            t = threading.Thread(target=handle_prompt, args=(req_id, params), daemon=True)
            t.start()
        elif method == "session/cancel":
            cancel_event.set()
        elif req_id is not None:
            send({"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": "unknown"}})


if __name__ == "__main__":
    main()
