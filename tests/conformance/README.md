# MCP conformance harness

Black-box tests for the MCP server agent-nvim exposes over HTTP. Each suite
starts its own throwaway `nvim --headless` from the working tree, talks plain
HTTP to it, and reports PASS/FAIL lines; nothing here touches a running
Neovim and no plugin manager is involved (`-u NONE` plus `set rtp^=`).

```sh
tests/conformance/run.sh                    # every suite
tests/conformance/run.sh eras mrtr          # a subset
tests/conformance/run.sh --keep mrtr        # keep logs and ready files
```

Requirements: `nvim` ≥ 0.11 on `$PATH` and `python3` (3.8+, stdlib only) —
no third-party Python packages. The `review_flow` suite also uses `git` to
build its temporary branch fixture.

The runner exits non-zero if any check fails, so it doubles as a regression
gate for protocol work.

## Suites

| Suite | Checks | What it pins down |
| --- | --- | --- |
| `eras` | 58 modern / 16 legacy | `server/discover` (supported versions, `ttlMs`, `cacheScope`, `serverInfo`, `instructions`), cacheable-result fields, `Mcp-Method`/`Mcp-Name`/`MCP-Protocol-Version` header validation, `-32020`/`-32022` error shapes, the methods 2026-07-28 removed (`initialize`, `ping`, `resources/subscribe`), Origin checks, per-request `_meta` capabilities, and that a legacy `initialize` client still sees an unchanged 2025-11-25 server |
| `subscriptions` | 27 | `subscriptions/listen`: `notifications/subscriptions/acknowledged` first, the `subscriptionId` `_meta` on every message, list-changed and `resourceSubscriptions` delivery, and progress notifications for a request that has its own response stream |
| `shutdown` | 5 | the same stream, but the server stops 2.5 s in: the subscription is completed with a `complete` result and the stream closes |
| `mrtr` | 53 | Multi Round-Trip Requests: capability gating, `input_required` + `requestState`, the retry completing the call, reject/decline outcomes, replay and tampering refusal, method/target/parameter binding, expiry, `sampling/createMessage` over the same path, the retry fields being ignored by other methods, and the shipped `edit_file`/`write_file` review end to end — including byte-exact `write_file` content |
| `review_flow` | 85 | Branch review: merge-base scope resolution, review records and editable Markdown buffers, chat completion callbacks and background sessions, tour metadata/linking, end-of-tour follow-up chat, and shared PR prompt scope semantics |

## How a suite runs

`run.sh` boots one server per suite (the `eras` suite boots two, for the
modern-era on/off switch) and waits for a `ready.json` handshake:

1. Neovim runs with `$AGENT_NVIM_CONFORMANCE_DIR` set to a per-suite directory.
2. `lib/probes.lua` registers the probe tools (`test_progress`, `test_input`,
   `test_expired`, `test_sample`) after a short defer — registering earlier is
   pointless because plugin start-up resets the registry — then writes
   `ready.json` with the URL from the lockfile.
3. The runner polls for `ready.json`, reads the URL (the port is `0`, so the
   kernel picked one), and runs the Python suite against it.
4. The editor is terminated; with `--keep` the logs stay behind for inspection.

The server's cwd, and `$AGENT_NVIM_CONFORMANCE_WORKSPACE` (the directory the
suites put scratch files in), are the same per-suite scratch directory, so
relative paths in a tool call mean the same thing on both sides and nothing is
written into the repository.

| Variable | Used by | Meaning |
| --- | --- | --- |
| `AGENT_NVIM_CONFORMANCE_DIR` | `lib/probes.lua` | where to write `ready.json`; set by the runner |
| `AGENT_NVIM_CONFORMANCE_STOP_MS` | `lib/probes.lua` | stop the server after this many ms (> 500); drives the shutdown suite |
| `AGENT_NVIM_CONFORMANCE_WORKSPACE` | the suites | directory for scratch files; defaults to the cwd |

## Adding a check

Checks live in `suites/<name>.py` and use `lib/probe.py`:

```python
status, headers, payload = client.tool("my_tool", {"arg": 1}, id=42)
check.check("my_tool answers", status == 200 and payload["result"]["resultType"] == "complete", payload)
```

`client.post` sends a raw body (use it for header and `_meta` variations),
`client.call` builds a well-formed modern request, `client.tool` additionally
hoists `requestState`/`inputResponses` onto the params level the way a client
must, and `client.stream` opens an SSE response. Sentinels `OMIT` and
`DERIVE` control whether a header is dropped or derived from the body.

Probe tools are registered in `lib/probes.lua`; add one there if the check
needs server-side behaviour that the shipped tools do not produce.
