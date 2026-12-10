#!/usr/bin/env python3
"""2026-07-28 `subscriptions/listen` and progress-on-request-stream.

usage: subscriptions.py <base-url> [--shutdown]

The shutdown mode expects the harness to have started the server with a
self-stop timer (`AGENT_NVIM_CONFORMANCE_STOP_MS`); it asserts that an open
subscription is closed with a `complete` result instead of a dropped socket.
"""

import os
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))

from probe import META_SUBSCRIPTION, main, request_body  # noqa: E402

MODE = "shutdown" if "--shutdown" in sys.argv[2:] else "normal"


def _progress_body(id, token):
    body = request_body("tools/call", {"name": "test_progress", "arguments": {}}, id)
    body["params"]["_meta"]["progressToken"] = token
    return body


def listen_body(id, notifications):
    params = {"notifications": notifications} if notifications is not None else {}
    return request_body("subscriptions/listen", params, id)


def new_buffer_file(tag):
    """A file for `buffer_open`, outside the repo so a crash leaves no litter."""
    directory = tempfile.mkdtemp(prefix="agent-nvim-conformance-")
    path = os.path.join(directory, "%s.txt" % tag)
    with open(path, "w") as fh:
        fh.write("hello from %s\n" % tag)
    return path


def suite_normal(client, check):
    # 1. discover advertises subscription support
    status, _, parsed = client.call("server/discover", id=1)
    caps = ((parsed or {}).get("result") or {}).get("capabilities") or {}
    resources = caps.get("resources") or {}
    check.check("discover: resources.subscribe advertised", resources.get("subscribe") is True, caps)
    check.check("discover: resources.listChanged advertised", resources.get("listChanged") is True, caps)

    # 2. listen acknowledges first, carrying the subscription id
    requested = {"resourcesListChanged": True, "resourceSubscriptions": ["nvim://buffer/current"]}
    stream = client.stream(listen_body(101, requested))
    check.check("listen: response is text/event-stream", stream.headers.get("content-type") == "text/event-stream", stream.headers)
    ack = stream.read()
    check.check(
        "listen: first message is the acknowledgment",
        (ack or {}).get("method") == "notifications/subscriptions/acknowledged",
        ack,
    )
    check.check("listen: ack carries subscriptionId", ((ack or {}).get("params") or {}).get("_meta", {}).get(META_SUBSCRIPTION) == 101, ack)
    check.check(
        "listen: ack echoes the honored filter",
        ((ack or {}).get("params") or {}).get("notifications") == requested,
        (ack or {}).get("params", {}).get("notifications"),
    )

    # 3./4. editor events reach the stream, tagged with the subscription id
    client.tool("buffer_open", {"file": new_buffer_file("update")})
    seen = {}
    deadline = time.time() + 6
    while time.time() < deadline and not {"updated", "list"} <= set(seen):
        msg = stream.read(2.0)
        if msg is None:
            continue
        method = msg.get("method")
        sub_id = ((msg.get("params") or {}).get("_meta") or {}).get(META_SUBSCRIPTION)
        if method == "notifications/resources/updated":
            seen["updated"] = msg
        elif method == "notifications/resources/list_changed":
            seen["list"] = msg
        if method in ("notifications/resources/updated", "notifications/resources/list_changed"):
            seen.setdefault("ids", set()).add(sub_id)

    check.check("update: notifications carry subscriptionId", seen.get("ids") == {101}, seen.get("ids"))
    updated = seen.get("updated")
    check.check("update: notifications/resources/updated delivered", updated is not None, seen)
    check.check(
        "update: uri is nvim://buffer/current",
        ((updated or {}).get("params") or {}).get("uri") == "nvim://buffer/current",
        updated,
    )
    check.check("update: notifications/resources/list_changed delivered", seen.get("list") is not None, seen)

    # 5. a second subscription with a different filter must not get resource updates
    quiet = client.stream(listen_body(202, {"promptsListChanged": True}))
    qack = quiet.read()
    check.check("multi: second stream acks its own id", ((qack or {}).get("params") or {}).get("_meta", {}).get(META_SUBSCRIPTION) == 202, qack)
    client.tool("buffer_open", {"file": new_buffer_file("quiet")})
    stray = quiet.read(2.0)
    check.check("filter: unrequested notification types are not sent", stray is None, stray)
    check.check("multi: first stream still live after second opened", not stream.eof)

    # 6. empty filter is legal and yields an empty notifications object
    empty = client.stream(listen_body(303, None))
    eack = empty.read()
    honored = ((eack or {}).get("params") or {}).get("notifications")
    check.check("filter: omitted notifications -> empty object", honored == {}, honored)
    check.check(
        "filter: empty subscription still acknowledged",
        (eack or {}).get("method") == "notifications/subscriptions/acknowledged",
        eack,
    )
    empty.close()

    # 7. malformed filters are rejected with -32602 / HTTP 400
    status, _, parsed = client.post(listen_body(404, {"resourceSubscriptions": "nvim://cursor"}))
    check.check("bad filter: HTTP 400", status == 400, status)
    check.check("bad filter: -32602 invalid params", (parsed or {}).get("error", {}).get("code") == -32602, parsed)

    # 8. progress on a request's own stream (2026 requirement)
    progress = client.stream(_progress_body(506, "tok-2"), method="tools/call", name="test_progress")
    notes = []
    result = None
    for _ in range(4):
        msg = progress.read(5.0)
        if msg is None:
            break
        if msg.get("method") == "notifications/progress":
            notes.append(msg)
        elif msg.get("id") == 506:
            result = msg
    check.check("progress: two progress notifications arrived", len(notes) == 2, notes)
    if notes:
        first = notes[0]["params"]
        check.check("progress: token echoed", first.get("progressToken") == "tok-2", first)
        check.check(
            "progress: values increase",
            float(first.get("progress", 0)) < float(notes[-1]["params"].get("progress", 0)),
            notes,
        )
        check.check("progress: message carried", first.get("message") == "step 1", first)
    check.check(
        "progress: final result follows on the same stream",
        (result or {}).get("result", {}).get("resultType") == "complete",
        result,
    )
    check.check("progress: stream closes after the result", progress.expect_eof(3.0))
    progress.close()

    # 9. plain tools/call stays JSON
    status, headers, parsed = client.tool("test_progress", id=507)
    check.check(
        "tools/call without progressToken stays application/json",
        headers.get("content-type") == "application/json",
        headers.get("content-type"),
    )

    # 10. abrupt client disconnect: server survives and forgets the stream
    stream.close()
    time.sleep(0.2)
    client.tool("buffer_open", {"file": new_buffer_file("after-close")})
    status, _, parsed = client.call("server/discover", id=11)
    check.check(
        "disconnect: server still answers after a stream is dropped",
        status == 200 and ((parsed or {}).get("result") or {}).get("supportedVersions"),
        parsed,
    )
    fresh = client.stream(listen_body(606, {"resourcesListChanged": True}))
    fack = fresh.read()
    check.check(
        "disconnect: new subscriptions still work",
        ((fack or {}).get("params") or {}).get("_meta", {}).get(META_SUBSCRIPTION) == 606,
        fack,
    )
    fresh.close()
    quiet.close()

    # 11. server/discover still validates headers (regression guard)
    status, _, parsed = client.post(request_body("server/discover", id=12), version="1900-01-01")
    check.check(
        "discover: header/body mismatch still -32020",
        status == 400 and parsed.get("error", {}).get("code") == -32020,
        parsed,
    )


def suite_shutdown(client, check):
    stream = client.stream(listen_body(707, {"resourcesListChanged": True}))
    ack = stream.read()
    check.check(
        "shutdown: acknowledged before the stop",
        (ack or {}).get("method") == "notifications/subscriptions/acknowledged",
        ack,
    )

    completion = stream.read(8.0)
    if completion is None:
        # keep-alive comments may be interleaved; keep reading until EOF
        completion = stream.read(2.0)
    check.check("shutdown: completion result sent", (completion or {}).get("id") == 707, completion)
    result = (completion or {}).get("result") or {}
    check.check("shutdown: resultType complete", result.get("resultType") == "complete", completion)
    check.check("shutdown: completion carries subscriptionId", (result.get("_meta") or {}).get(META_SUBSCRIPTION) == 707, completion)
    check.check("shutdown: stream then closes", stream.expect_eof(5.0))
    stream.close()


def run(client, check):
    if MODE == "shutdown":
        suite_shutdown(client, check)
    else:
        suite_normal(client, check)


if __name__ == "__main__":
    sys.exit(main(run, title="%s (%s)" % (sys.argv[1], MODE)))
