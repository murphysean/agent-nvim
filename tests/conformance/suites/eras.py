#!/usr/bin/env python3
"""Dual-era conformance: 2026-07-28 vs the legacy `initialize` era.

usage: eras.py <base-url> <1|0>      # 1 = modern era enabled in the server

Covers `server/discover`, cacheable-result fields, header validation,
`UnsupportedProtocolVersionError`, the methods the modern era removed, and
that a legacy client sees an unchanged 2025-11-25 server.
"""

import base64
import os
import re
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))

from probe import LEGACY_MV, META_SERVER_INFO, MV, OMIT, main  # noqa: E402


def plugin_version():
    """Read the version the plugin reports, so CI doesn't hard-code a release."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "lua", "agent-nvim", "version.lua")
    with open(path) as handle:
        match = re.search(r'return\s+"([^"]+)"', handle.read())
    if not match:
        raise SystemExit(f"could not read version from {path}")
    return match.group(1)


EXPECTED_VERSION = plugin_version()


def body_for(method, params=None, id=1):
    """A modern request body with a well-formed `_meta` block."""
    meta_block = {"io.modelcontextprotocol/protocolVersion": MV, "io.modelcontextprotocol/clientCapabilities": {}}
    return {"jsonrpc": "2.0", "id": id, "method": method, "params": dict(params or {}, _meta=meta_block)}


def discover(client):
    return client.call("server/discover", id=1)


def modern(client, check):
    check.section("server/discover")
    status, headers, payload = discover(client)
    r = payload.get("result", {})
    check.check("status 200", status == 200, status)
    check.check("resultType complete", r.get("resultType") == "complete", r.get("resultType"))
    supported = r.get("supportedVersions") or []
    check.check("advertises 2026-07-28 first", supported[:1] == [MV], supported)
    check.check("advertises 2025-11-25", LEGACY_MV in supported, supported)
    check.check("ttlMs 3600000", r.get("ttlMs") == 3600000, r.get("ttlMs"))
    check.check("cacheScope public", r.get("cacheScope") == "public", r.get("cacheScope"))
    info = ((r.get("_meta") or {}).get(META_SERVER_INFO)) or {}
    check.check("serverInfo name+version", info.get("name") == "neovim-mcp" and info.get("version") == EXPECTED_VERSION, (info, EXPECTED_VERSION))
    check.check("no Mcp-Session-Id header", "mcp-session-id" not in headers, headers.keys())
    caps = r.get("capabilities") or {}
    check.check("capabilities.tools present", "tools" in caps, caps)
    # Modern clients subscribe via `subscriptions/listen`, so the flag is
    # truthful for them even though `resources/subscribe` is gone.
    resources = caps.get("resources") or {}
    check.check("modern caps advertise resources.subscribe (listen-based)", resources.get("subscribe") is True, resources)
    check.check("instructions present", isinstance(r.get("instructions"), str) and len(r["instructions"]) > 10)

    check.section("tools/list (modern, valid)")
    status, headers, payload = client.call("tools/list", id=2)
    r = payload.get("result", {})
    check.check("status 200", status == 200, status)
    check.check("resultType complete", r.get("resultType") == "complete", r.get("resultType"))
    check.check("ttlMs 300000", r.get("ttlMs") == 300000, r.get("ttlMs"))
    check.check("cacheScope public", r.get("cacheScope") == "public", r.get("cacheScope"))
    check.check("tools non-empty", isinstance(r.get("tools"), list) and len(r["tools"]) > 0, len(r.get("tools") or []))
    info = ((r.get("_meta") or {}).get(META_SERVER_INFO)) or {}
    check.check("_meta.serverInfo", info.get("version") == EXPECTED_VERSION, (info, EXPECTED_VERSION))
    check.check("no Mcp-Session-Id header", "mcp-session-id" not in headers, headers.keys())

    check.section("header validation")
    body = body_for("tools/list", id=3)
    status, _, payload = client.post(body, method=OMIT)
    check.check("missing Mcp-Method -> 400/-32020", status == 400 and payload.get("error", {}).get("code") == -32020, (status, payload))

    status, _, payload = client.post(body, method="tools/call")
    check.check("Mcp-Method mismatch -> 400/-32020", status == 400 and payload.get("error", {}).get("code") == -32020, (status, payload))

    # Header disagrees with the body's `_meta` version.
    status, _, payload = client.post(body, version=LEGACY_MV)
    check.check("protocol version mismatch -> 400/-32020", status == 400 and payload.get("error", {}).get("code") == -32020, (status, payload))

    bad_meta = {
        "_meta": {
            "io.modelcontextprotocol/protocolVersion": "1900-01-01",
            "io.modelcontextprotocol/clientCapabilities": {},
        }
    }
    status, _, payload = client.post({"jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": bad_meta}, version="1900-01-01")
    err = payload.get("error", {})
    check.check("unsupported version -> 400/-32022", status == 400 and err.get("code") == -32022, (status, err))
    data = err.get("data") or {}
    check.check(
        "unsupported version data",
        data.get("requested") == "1900-01-01" and MV in (data.get("supported") or []),
        data,
    )

    body = {
        "jsonrpc": "2.0",
        "id": 4,
        "method": "tools/list",
        "params": {"_meta": {"io.modelcontextprotocol/protocolVersion": MV}},
    }
    status, _, payload = client.post(body)
    check.check("missing clientCapabilities -> 400/-32602", status == 400 and payload.get("error", {}).get("code") == -32602, (status, payload))

    removed = [
        ("initialize", None),
        ("ping", None),
        ("resources/subscribe", "nvim://cursor"),
    ]
    for method, uri in removed:
        params = {"_meta": {"io.modelcontextprotocol/protocolVersion": MV, "io.modelcontextprotocol/clientCapabilities": {}}}
        if method == "initialize":
            params["capabilities"] = {}
        if uri is not None:
            params["uri"] = uri
        body = {"jsonrpc": "2.0", "id": 5, "method": method, "params": params}
        status, _, payload = client.post(body, method=method)
        check.check("%s removed -> 404/-32601" % method, status == 404 and payload.get("error", {}).get("code") == -32601, (status, payload))

    check.section("tools/call")
    status, _, payload = client.call("tools/call", {"name": "nvim_info", "arguments": {}}, id=8)
    check.check("tools/call without Mcp-Name -> 400/-32020", status == 400 and payload.get("error", {}).get("code") == -32020, (status, payload))

    status, _, payload = client.tool("nvim_info", id=8)
    r = payload.get("result", {})
    check.check("tools/call with Mcp-Name -> 200", status == 200, status)
    check.check("resultType complete", r.get("resultType") == "complete", r.get("resultType"))
    check.check("content present", isinstance(r.get("content"), list) and len(r["content"]) > 0, r.get("content"))
    info = ((r.get("_meta") or {}).get(META_SERVER_INFO)) or {}
    check.check("_meta.serverInfo on tool result", info.get("name") == "neovim-mcp", info)

    status, _, payload = client.call("tools/call", {"name": "nvim_info", "arguments": {}}, id=30, name="some_other_tool")
    check.check("Mcp-Name mismatch -> 400/-32020", status == 400 and payload.get("error", {}).get("code") == -32020, (status, payload))

    status, _, payload = client.tool("no_such_tool", id=31)
    check.check("unknown tool -> JSON-RPC error, not HTTP 400", status == 200 and payload.get("error", {}).get("code") == -32602, (status, payload))

    check.section("resources")
    status, _, payload = client.call("resources/list", id=9)
    r = payload.get("result", {})
    resources = r.get("resources") or []
    check.check(
        "resources/list 200 + private/ttl0",
        status == 200 and r.get("cacheScope") == "private" and r.get("ttlMs") == 0,
        (status, r.get("cacheScope"), r.get("ttlMs")),
    )
    uri = next((res.get("uri") for res in resources if "cursor" in (res.get("uri") or "")), None)
    if uri is None and resources:
        uri = resources[0].get("uri")
    check.check("found a resource uri", uri is not None, uri)

    if uri:
        encoded = "=?base64?" + base64.b64encode(uri.encode()).decode() + "?="
        body = body_for("resources/read", {"uri": uri}, id=10)
        status, _, payload = client.post(body, name=encoded)
        r = payload.get("result", {})
        check.check("resources/read base64 Mcp-Name -> 200", status == 200, (status, payload))
        check.check("read resultType + private", r.get("resultType") == "complete" and r.get("cacheScope") == "private", r.get("cacheScope"))
        check.check("contents present", isinstance(r.get("contents"), list) and len(r["contents"]) > 0)

        status, _, payload = client.post(body, name=uri)
        check.check("resources/read plain Mcp-Name -> 200", status == 200, (status, payload))

        body = body_for("resources/read", {"uri": "file:///nope.txt"}, id=11)
        status, _, payload = client.post(body, name="file:///nope.txt")
        check.check("unknown resource -> -32602 (modern)", payload.get("error", {}).get("code") == -32602, payload)

    check.section("prompts")
    status, _, payload = client.call("prompts/list", id=12)
    r = payload.get("result", {})
    check.check(
        "prompts/list 200 + cacheable",
        status == 200 and r.get("resultType") == "complete" and r.get("ttlMs") == 300000,
        (status, r.get("ttlMs")),
    )

    check.section("origin")
    body = body_for("server/discover", id=13)
    status, _, _ = client.post(body, headers={"Origin": "http://evil.example"})
    check.check("invalid Origin -> 403", status == 403, status)
    status, _, _ = client.post(body, headers={"Origin": "http://localhost:3000"})
    check.check("localhost Origin -> 200", status == 200, status)

    check.section("session header ignored")
    status, headers, _ = client.post(body_for("tools/list", id=14), headers={"Mcp-Session-Id": "deadbeef"})
    check.check("modern ignores Mcp-Session-Id", status == 200 and "mcp-session-id" not in headers, (status, headers.keys()))


def modern_disabled(client, check):
    check.section("modern era disabled")
    status, _, payload = discover(client)
    err = payload.get("error", {})
    check.check("discover rejected 400/-32022", status == 400 and err.get("code") == -32022, (status, err))
    supported = (err.get("data") or {}).get("supported", [])
    check.check("supported excludes 2026-07-28", MV not in supported and LEGACY_MV in supported, supported)

    status, _, payload = client.call("tools/list", id=2)
    check.check("modern tools/list -> 400/-32022", status == 400 and payload.get("error", {}).get("code") == -32022, (status, payload))


def legacy(client, check):
    check.section("legacy era unchanged")
    body = {
        "jsonrpc": "2.0",
        "id": 20,
        "method": "initialize",
        "params": {"protocolVersion": LEGACY_MV, "capabilities": {}, "clientInfo": {"name": "legacy", "version": "1"}},
    }
    status, headers, payload = client.post(body, version=OMIT)
    r = payload.get("result", {})
    session_id = headers.get("mcp-session-id")
    check.check("legacy initialize 200", status == 200, (status, payload))
    check.check("legacy negotiates 2025-11-25", r.get("protocolVersion") == LEGACY_MV, r.get("protocolVersion"))
    check.check("legacy returns serverInfo version", (r.get("serverInfo") or {}).get("version") == EXPECTED_VERSION)
    check.check("legacy mints Mcp-Session-Id", bool(session_id), headers.keys())
    check.check("legacy result has no resultType", "resultType" not in r, list(r.keys()))
    check.check("legacy caps keep resources.subscribe", ((r.get("capabilities") or {}).get("resources") or {}).get("subscribe") is True)

    body = {
        "jsonrpc": "2.0",
        "id": 21,
        "method": "initialize",
        "params": {"protocolVersion": MV, "capabilities": {}, "clientInfo": {"name": "legacy", "version": "1"}},
    }
    status, _, payload = client.post(body, version=OMIT)
    r = payload.get("result", {})
    check.check("legacy initialize asking 2026 -> 2025-11-25", status == 200 and r.get("protocolVersion") == LEGACY_MV, (status, r.get("protocolVersion")))

    if not session_id:
        return
    legacy_headers = {"Mcp-Session-Id": session_id}

    body = {"jsonrpc": "2.0", "id": 22, "method": "tools/list", "params": {}}
    status, _, payload = client.post(body, version=OMIT, headers=legacy_headers)
    r = payload.get("result", {})
    check.check("legacy tools/list 200", status == 200, (status, payload))
    check.check("legacy tools/list has no resultType/ttlMs", "resultType" not in r and "ttlMs" not in r, list(r.keys()))

    body = {"jsonrpc": "2.0", "id": 23, "method": "ping", "params": {}}
    status, _, payload = client.post(body, version=OMIT, headers=legacy_headers)
    check.check("legacy ping 200 + object result", status == 200 and payload.get("result") == {}, (status, payload))

    body = {"jsonrpc": "2.0", "id": 24, "method": "resources/subscribe", "params": {"uri": "nvim://cursor"}}
    status, _, payload = client.post(body, version=OMIT, headers=legacy_headers)
    check.check("legacy resources/subscribe 200", status == 200, (status, payload))

    body = {"jsonrpc": "2.0", "id": 25, "method": "resources/read", "params": {"uri": "nvim://cursor"}}
    status, _, payload = client.post(body, version=OMIT, headers=legacy_headers)
    check.check("legacy resources/read 200", status == 200, (status, payload))

    body = {"jsonrpc": "2.0", "id": 26, "method": "tools/call", "params": {"name": "nvim_info", "arguments": {}}}
    status, _, payload = client.post(body, version=OMIT, headers=legacy_headers)
    r = payload.get("result", {})
    check.check("legacy tools/call 200 + no resultType", status == 200 and "resultType" not in r, (status, list(r.keys())))


def run(client, check):
    expect_modern = sys.argv[2] == "1"
    if expect_modern:
        modern(client, check)
    else:
        modern_disabled(client, check)
    legacy(client, check)


if __name__ == "__main__":
    sys.exit(main(run, title="%s (expect modern=%s)" % (sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else "?")))
