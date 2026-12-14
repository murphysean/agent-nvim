"""Transport and assertions shared by the conformance suites.

The harness is black-box: `run.sh` boots a throwaway `nvim --headless` from the
working tree and hands each suite the server URL; everything below talks HTTP
to it and reads JSON or SSE back.
"""

import http.client
import json
import os
import socket
import sys
import time
import urllib.parse

#: The revision this server implements natively.
MV = "2026-07-28"
#: The revision legacy `initialize` clients are answered with.
LEGACY_MV = "2025-11-25"

META_PROTOCOL = "io.modelcontextprotocol/protocolVersion"
META_CLIENT_CAPS = "io.modelcontextprotocol/clientCapabilities"
META_CLIENT_INFO = "io.modelcontextprotocol/clientInfo"
META_SERVER_INFO = "io.modelcontextprotocol/serverInfo"
META_SUBSCRIPTION = "io.modelcontextprotocol/subscriptionId"

#: Sentinel meaning "leave the field out entirely" (as opposed to None, which
#: means "present but empty").
OMIT = object()
#: Sentinel meaning "derive from the request body" (the normal case).
DERIVE = object()


def meta(version=MV, capabilities=None, client_info=None):
    """Build a modern request `_meta` block.

    `capabilities=OMIT` omits the member (a protocol violation the server must
    reject); `None` sends an empty object.
    """
    block = {META_PROTOCOL: version}
    if capabilities is not OMIT:
        block[META_CLIENT_CAPS] = {} if capabilities is None else capabilities
    if client_info is not OMIT:
        block[META_CLIENT_INFO] = client_info or {"name": "conformance", "version": "1"}
    return block


def request_body(method, params=None, id=1, version=MV, capabilities=None, client_info=None):
    body = {"jsonrpc": "2.0", "method": method}
    if id is not None:
        body["id"] = id
    p = dict(params or {})
    p["_meta"] = meta(version=version, capabilities=capabilities, client_info=client_info)
    body["params"] = p
    return body


class Checker:
    """Collects PASS/FAIL lines and turns them into an exit code."""

    def __init__(self, title):
        self.title = title
        self.results = []
        print("== %s ==" % title)

    def section(self, name):
        print("\n-- %s --" % name)

    def check(self, name, cond, detail=""):
        ok = bool(cond)
        self.results.append((name, ok))
        if ok:
            print("  PASS  " + name)
        else:
            print("  FAIL  " + name + ("   " + str(detail) if detail != "" else ""))
        return ok

    def finish(self):
        failed = [name for name, ok in self.results if not ok]
        print("\n%d passed, %d failed" % (len(self.results) - len(failed), len(failed)))
        if failed:
            print("FAILED: " + ", ".join(failed))
        return 1 if failed else 0


class Client:
    """Minimal MCP-over-HTTP client for the probe suites."""

    def __init__(self, url, token=None):
        parts = urllib.parse.urlparse(url if url.endswith("/mcp") else url + "/mcp")
        self.host = parts.hostname
        self.port = parts.port or 80
        self.path = parts.path
        self.token = token if token is not None else os.environ.get("AGENT_NVIM_CONFORMANCE_TOKEN", "")

    def post(self, body, method=DERIVE, name=None, version=MV, headers=None, raw=None):
        """POST a JSON-RPC body.

        `method=OMIT` drops the `Mcp-Method` header, `version=OMIT` drops
        `MCP-Protocol-Version`; otherwise both default to the body's values.
        """
        data = raw if raw is not None else json.dumps(body)
        hdrs = {
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        }
        if self.token:
            hdrs["Authorization"] = "Bearer " + self.token
        if method is DERIVE:
            method = body.get("method")
        if method is not OMIT:
            hdrs["Mcp-Method"] = method
        if name is not None:
            hdrs["Mcp-Name"] = name
        if version is not OMIT:
            hdrs["MCP-Protocol-Version"] = version
        hdrs.update(headers or {})

        conn = http.client.HTTPConnection(self.host, self.port, timeout=15)
        try:
            conn.request("POST", self.path, body=data, headers=hdrs)
            resp = conn.getresponse()
            payload = resp.read().decode()
            out_headers = {k.lower(): v for k, v in resp.getheaders()}
            status = resp.status
        finally:
            conn.close()
        try:
            parsed = json.loads(payload) if payload else None
        except Exception:
            parsed = payload
        return status, out_headers, parsed

    def call(self, method, params=None, id=1, name=None, capabilities=None, version=MV):
        """POST a modern request, deriving `_meta` from the arguments."""
        body = request_body(method, params, id=id, version=version if version is not OMIT else MV, capabilities=capabilities)
        return self.post(body, method=method, name=name, version=version)

    def tool(self, name, arguments=None, id=1, capabilities=None, retry=None):
        """Call a tool, hoisting MRTR retry fields to the params level.

        `InputResponseRequestParams` puts `inputResponses` and `requestState`
        next to `name`/`arguments`, not inside the tool's own arguments.
        """
        params = {"name": name, "arguments": dict(arguments or {})}
        params.update(retry or {})
        return self.call("tools/call", params, id=id, name=name, capabilities=capabilities)

    def stream(self, body, method="subscriptions/listen", name=None, version=MV):
        return Stream(self, body, method=method, name=name, version=version)


class Stream:
    """A long-lived SSE response on a POST request."""

    def __init__(self, client, body, method="subscriptions/listen", name=None, version=MV):
        self.sock = socket.create_connection((client.host, client.port), timeout=15)
        data = json.dumps(body)
        hdrs = {
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            "MCP-Protocol-Version": version,
            "Mcp-Method": method,
            "Content-Length": str(len(data.encode())),
        }
        if getattr(client, "token", ""):
            hdrs["Authorization"] = "Bearer " + client.token
        if name is not None:
            hdrs["Mcp-Name"] = name
        head = "POST %s HTTP/1.1\r\nHost: %s:%d\r\n" % (client.path, client.host, client.port)
        head += "".join("%s: %s\r\n" % (k, v) for k, v in hdrs.items())
        self.sock.sendall((head + "\r\n" + data).encode())
        self.buf = b""
        raw_head = self._read_head()
        self.status = int(raw_head.split("\r\n")[0].split()[1])
        self.headers = {}
        for line in raw_head.split("\r\n")[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                self.headers[k.strip().lower()] = v.strip()
        self.eof = False

    def _read_head(self):
        while b"\r\n\r\n" not in self.buf:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise RuntimeError("stream closed before headers")
            self.buf += chunk
        head, self.buf = self.buf.split(b"\r\n\r\n", 1)
        return head.decode()

    def read(self, timeout=3.0):
        """Return the next JSON message, or None on timeout/EOF."""
        deadline = time.time() + timeout
        while True:
            idx = self.buf.find(b"\n\n")
            if idx >= 0:
                chunk, self.buf = self.buf[:idx], self.buf[idx + 2 :]
                lines = chunk.decode(errors="replace").split("\n")
                data = "\n".join(line[5:].lstrip() for line in lines if line.startswith("data:"))
                if data.strip():
                    return json.loads(data)
                continue  # comment-only block (keep-alive)
            remaining = deadline - time.time()
            if remaining <= 0:
                return None
            self.sock.settimeout(remaining)
            try:
                chunk = self.sock.recv(65536)
            except socket.timeout:
                return None
            if not chunk:
                self.eof = True
                return None
            self.buf += chunk

    def expect_eof(self, timeout=3.0):
        msg = self.read(timeout)
        return msg is None and self.eof

    def close(self):
        try:
            self.sock.close()
        except Exception:
            pass


def result_of(payload):
    return (payload or {}).get("result") or {}


def error_of(payload):
    return (payload or {}).get("error") or {}


def text_of(payload):
    content = result_of(payload).get("content") or []
    if isinstance(content, list) and content:
        return content[0].get("text", "")
    return ""


def main(fn, title=None):
    """Run a suite function that takes a `(Client, Checker)` pair."""
    client = Client(sys.argv[1])
    checker = Checker(title or client.path)
    fn(client, checker)
    return checker.finish()
