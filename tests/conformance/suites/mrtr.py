#!/usr/bin/env python3
"""Multi Round-Trip Requests (2026-07-28) conformance.

usage: mrtr.py <base-url>

Exercises the `input_required` round trip through throwaway probe tools
registered by `lib/probes.lua`, then through the shipped `edit_file` /
`write_file` review: capability gating, the signed requestState envelope
(integrity, expiry, request binding, single use), and both review outcomes.
"""

import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))

from probe import META_SERVER_INFO, error_of, main, result_of, text_of  # noqa: E402

ELICIT = {"elicitation": {"form": {}}}
SAMPLING = {"sampling": {}}
WORKSPACE = os.environ.get("AGENT_NVIM_CONFORMANCE_WORKSPACE") or os.getcwd()
SCRATCH_FILES = []


def scratch(name, content):
    path = os.path.join(WORKSPACE, name)
    with open(path, "w") as fh:
        fh.write(content)
    SCRATCH_FILES.append(path)
    return path


def read(path):
    with open(path) as fh:
        return fh.read()


def accept(key="review", decision="accept", reason=None):
    content = {"decision": decision}
    if reason is not None:
        content["reason"] = reason
    return {key: {"action": "accept", "content": content}}


def first_round_trip(client, check):
    check.section("capability gate")
    status, headers, body = client.tool("test_input", {"note": "gate"}, id=101, capabilities={})
    check.check("gate: tools/call without capabilities still answers", status == 200, status)
    check.check("gate: plain result when elicitation is not declared", result_of(body).get("resultType") == "complete", body)
    check.check("gate: tool reports no MRTR", text_of(body) == "NO_MRTR", body)
    check.check("gate: response was JSON, not SSE", headers.get("content-type", "").startswith("application/json"), headers)

    check.section("first round trip")
    status, headers, payload = client.tool("test_input", {"note": "accept"}, id=102, capabilities=ELICIT)
    result = result_of(payload)
    check.check("mrtr: first call answers HTTP 200", status == 200, status)
    check.check("mrtr: response is JSON, not SSE", headers.get("content-type", "").startswith("application/json"), headers)
    check.check("mrtr: resultType is input_required", result.get("resultType") == "input_required", result)
    info = (result.get("_meta") or {}).get(META_SERVER_INFO) or {}
    check.check("mrtr: carries result _meta.serverInfo", info.get("name") == "neovim-mcp", result.get("_meta"))
    check.check("mrtr: interim result is not cacheable", "ttlMs" not in result and "cacheScope" not in result, result)

    requests = result.get("inputRequests") or {}
    review_request = requests.get("review") or {}
    check.check("mrtr: inputRequests carries the review key", bool(review_request), requests)
    check.check("mrtr: review request is elicitation/create", review_request.get("method") == "elicitation/create", review_request)
    params = review_request.get("params") or {}
    check.check("mrtr: elicitation is form mode", params.get("mode") == "form", params)
    check.check(
        "mrtr: elicitation asks for a decision",
        (params.get("requestedSchema") or {}).get("required") == ["decision"],
        params.get("requestedSchema"),
    )
    check.check("mrtr: elicitation message mentions the target", "Probe accept" in (params.get("message") or ""), params.get("message"))

    state = result.get("requestState")
    check.check("mrtr: requestState is present", isinstance(state, str) and len(state) > 20, state)
    check.check("mrtr: requestState is signed and opaque", isinstance(state, str) and state.startswith("mrtr1."), state)
    return state


def retry_suite(client, check, state):
    check.section("retry completes")
    status, _, done = client.tool(
        "test_input",
        {"note": "accept"},
        id=103,
        capabilities=ELICIT,
        retry={"requestState": state, "inputResponses": accept()},
    )
    done_result = result_of(done)
    check.check("mrtr: retry answers with a complete result", done_result.get("resultType") == "complete", done)
    check.check("mrtr: accepted decision reaches the handler", text_of(done) == "DECISION=accept", done)
    check.check("mrtr: retried result is not cacheable", "ttlMs" not in done_result and "cacheScope" not in done_result, done_result)

    check.section("outcomes")
    status, _, again = client.tool("test_input", {"note": "reject"}, id=104, capabilities=ELICIT)
    state2 = result_of(again).get("requestState")
    status, _, rejected = client.tool(
        "test_input",
        {"note": "reject"},
        id=105,
        capabilities=ELICIT,
        retry={"requestState": state2, "inputResponses": accept(decision="reject", reason="wrong file")},
    )
    check.check("mrtr: rejected decision reaches the handler", text_of(rejected) == "DECISION=reject REASON=wrong file", rejected)

    status, _, declined = client.tool("test_input", {"note": "decline"}, id=106, capabilities=ELICIT)
    state3 = result_of(declined).get("requestState")
    status, _, declined2 = client.tool(
        "test_input",
        {"note": "decline"},
        id=107,
        capabilities=ELICIT,
        retry={"requestState": state3, "inputResponses": {"review": {"action": "decline"}}},
    )
    check.check("mrtr: decline maps to reject", text_of(declined2) == "DECISION=reject REASON=declined by client", declined2)

    check.section("replay and tampering")
    status, _, replayed = client.tool(
        "test_input",
        {"note": "accept"},
        id=108,
        capabilities=ELICIT,
        retry={"requestState": state, "inputResponses": accept()},
    )
    err = error_of(replayed)
    check.check(
        "mrtr: a consumed requestState cannot be replayed",
        err.get("code") == -32602 and "already been used" in (err.get("message") or ""),
        replayed,
    )

    status, _, tampered = client.tool("test_input", {"note": "tamper"}, id=109, capabilities=ELICIT)
    state4 = result_of(tampered).get("requestState")
    flipped = "0" if state4[len("mrtr1.")] != "0" else "1"
    bad_state = state4[: len("mrtr1.")] + flipped + state4[len("mrtr1.") + 1 :]
    status, _, bad = client.tool(
        "test_input",
        {"note": "tamper"},
        id=110,
        capabilities=ELICIT,
        retry={"requestState": bad_state, "inputResponses": {"review": {"action": "accept"}}},
    )
    err = error_of(bad)
    check.check(
        "mrtr: tampered requestState is rejected",
        err.get("code") == -32602 and "integrity" in (err.get("message") or ""),
        bad,
    )

    status, _, garbage = client.tool(
        "test_input",
        {"note": "tamper"},
        id=111,
        capabilities=ELICIT,
        retry={"requestState": "not-a-state", "inputResponses": {"review": {"action": "accept"}}},
    )
    err = error_of(garbage)
    check.check("mrtr: unrecognisable requestState is rejected", err.get("code") == -32602, garbage)


def binding_suite(client, check):
    check.section("request binding")
    status, _, other = client.tool("test_input", {"note": "bound"}, id=112, capabilities={**ELICIT, **SAMPLING})
    state = result_of(other).get("requestState")
    status, _, crossed = client.tool(
        "test_sample",
        id=113,
        capabilities={**ELICIT, **SAMPLING},
        retry={"requestState": state, "inputResponses": {"answer": {"role": "assistant", "content": {"type": "text", "text": "x"}}}},
    )
    err = error_of(crossed)
    check.check("mrtr: state is bound to its target", err.get("code") == -32602 and "target" in (err.get("message") or ""), crossed)

    status, _, mismatched = client.tool(
        "test_input",
        {"note": "different arguments"},
        id=114,
        capabilities=ELICIT,
        retry={"requestState": state, "inputResponses": {"review": {"action": "accept"}}},
    )
    err = error_of(mismatched)
    check.check(
        "mrtr: state is bound to the request parameters",
        err.get("code") == -32602 and "parameters" in (err.get("message") or ""),
        mismatched,
    )

    check.section("expiry")
    status, _, expiring = client.tool("test_expired", id=115, capabilities=ELICIT)
    state6 = result_of(expiring).get("requestState")
    status, _, expired = client.tool(
        "test_expired",
        id=116,
        capabilities=ELICIT,
        retry={"requestState": state6, "inputResponses": {"review": {"action": "accept"}}},
    )
    err = error_of(expired)
    check.check("mrtr: expired requestState is rejected", err.get("code") == -32602 and "expired" in (err.get("message") or ""), expired)


def sampling_suite(client, check):
    check.section("sampling")
    status, _, sampled = client.tool("test_sample", id=117, capabilities=SAMPLING)
    result = result_of(sampled)
    check.check("sampling: input_required is issued", result.get("resultType") == "input_required", sampled)
    sample_request = (result.get("inputRequests") or {}).get("answer") or {}
    check.check("sampling: request type is sampling/createMessage", sample_request.get("method") == "sampling/createMessage", sample_request)
    sample_params = sample_request.get("params") or {}
    check.check("sampling: params carry the prompt", (sample_params.get("messages") or [{}])[0].get("role") == "user", sample_params)
    check.check("sampling: params carry maxTokens", sample_params.get("maxTokens") == 32, sample_params)

    status, _, answered = client.tool(
        "test_sample",
        id=118,
        capabilities=SAMPLING,
        retry={
            "requestState": result.get("requestState"),
            "inputResponses": {
                "answer": {
                    "role": "assistant",
                    "content": {"type": "text", "text": "hello"},
                    "model": "probe-model",
                    "stopReason": "endTurn",
                }
            },
        },
    )
    check.check("sampling: CreateMessageResult reaches the handler", text_of(answered) == "SAMPLE=hello", answered)

    status, _, no_sampling = client.tool("test_sample", id=119, capabilities=ELICIT)
    check.check("sampling: not requested when the client does not declare it", text_of(no_sampling) == "NO_MRTR", no_sampling)


def ignore_suite(client, check):
    check.section("ignored elsewhere")
    status, _, prompts = client.call(
        "prompts/get",
        {"name": "neovim-prefer", "arguments": {}, "inputResponses": {"review": {"action": "accept"}}},
        id=120,
        name="neovim-prefer",
        capabilities=ELICIT,
    )
    check.check("mrtr: inputResponses on prompts/get are tolerated", status == 200 and "result" in (prompts or {}), prompts)

    status, _, listed = client.call("tools/list", {"inputResponses": {"review": {"action": "accept"}}}, id=121, capabilities=ELICIT)
    check.check("mrtr: non-MRTR methods ignore the retry fields", status == 200 and bool((listed or {}).get("result")), listed)


def edit_file_suite(client, check):
    """The review the plugin actually ships, over the wire."""
    check.section("edit_file")
    # Client-delegated review is opt-in (review_via_client=false by default so
    # Neovim's native in-buffer diff UI handles reviews unless opted in).
    client.tool("lua_exec", {"code": "require('agent-nvim').config.review_via_client = true"}, id=129)
    target = scratch("conformance_edit.txt", "hello\nworld\n")

    status, _, pending = client.tool("edit_file", {"path": "conformance_edit.txt", "old_string": "hello", "new_string": "goodbye"}, id=130, capabilities=ELICIT)
    pending_result = result_of(pending)
    check.check("edit_file: review is delegated to the client", pending_result.get("resultType") == "input_required", pending)
    review_request = (pending_result.get("inputRequests") or {}).get("review") or {}
    check.check(
        "edit_file: review asks for the file by name",
        "conformance_edit.txt" in ((review_request.get("params") or {}).get("message") or ""),
        review_request,
    )
    check.check("edit_file: nothing is written before the answer", read(target) == "hello\nworld\n", read(target))

    status, _, applied = client.tool(
        "edit_file",
        {"path": "conformance_edit.txt", "old_string": "hello", "new_string": "goodbye"},
        id=131,
        capabilities=ELICIT,
        retry={"requestState": pending_result.get("requestState"), "inputResponses": accept()},
    )
    check.check("edit_file: retry applies the accepted edit", result_of(applied).get("resultType") == "complete", applied)
    check.check("edit_file: the file on disk changed", read(target) == "goodbye\nworld\n", read(target))
    check.check("edit_file: result reports the edit", text_of(applied).startswith("Edited conformance_edit.txt"), text_of(applied))

    check.section("rejection")
    # A second file: the first one now lives in a modified buffer, so editing it
    # again would work through the buffer rather than the bytes just written.
    target = scratch("conformance_reject.txt", "hello\nworld\n")
    status, _, pending_reject = client.tool(
        "edit_file",
        {"path": "conformance_reject.txt", "old_string": "hello", "new_string": "nope"},
        id=132,
        capabilities=ELICIT,
    )
    status, _, kept = client.tool(
        "edit_file",
        {"path": "conformance_reject.txt", "old_string": "hello", "new_string": "nope"},
        id=133,
        capabilities=ELICIT,
        retry={
            "requestState": result_of(pending_reject).get("requestState"),
            "inputResponses": accept(decision="reject", reason="not now"),
        },
    )
    check.check("edit_file: a rejection leaves the file alone", read(target) == "hello\nworld\n", read(target))
    check.check("edit_file: a rejection is reported as an error", result_of(kept).get("isError") is True, kept)
    check.check("edit_file: the reason reaches the agent", "not now" in text_of(kept), text_of(kept))

    check.section("write_file")
    target = scratch("conformance_write.txt", "original\n")
    status, _, pending_write = client.tool(
        "write_file",
        {"path": "conformance_write.txt", "content": "one\ntwo\n"},
        id=134,
        capabilities=ELICIT,
    )
    check.check("write_file: review is delegated to the client", result_of(pending_write).get("resultType") == "input_required", pending_write)
    check.check("write_file: nothing is written before the answer", read(target) == "original\n", read(target))

    status, _, wrote = client.tool(
        "write_file",
        {"path": "conformance_write.txt", "content": "one\ntwo\n"},
        id=135,
        capabilities=ELICIT,
        retry={"requestState": result_of(pending_write).get("requestState"), "inputResponses": accept()},
    )
    check.check("write_file: retry writes the file", result_of(wrote).get("resultType") == "complete", wrote)
    check.check("write_file: content landed on disk verbatim", read(target) == "one\ntwo\n", repr(read(target)))

    check.section("byte-exact writes")
    # `vim.split` keeps the empty field a trailing newline produces; a buffer
    # line holding "" would be written back as another newline.
    for index, payload in enumerate(["a\nb\n", "a\nb", "", "\n", "a\n\n"]):
        name = "conformance_exact_%d.txt" % index
        path = os.path.join(WORKSPACE, name)
        if os.path.exists(path):
            os.remove(path)
        status, _, _ = client.tool("write_file", {"path": name, "content": payload}, id=140 + index, capabilities=ELICIT)
        SCRATCH_FILES.append(path)
        expected = payload if payload.endswith("\n") or payload == "" else payload + "\n"
        got = read(path) if os.path.exists(path) else None
        check.check("write_file: %r round trips" % payload, got == expected, repr(got))


def run(client, check):
    try:
        state = first_round_trip(client, check)
        retry_suite(client, check, state)
        binding_suite(client, check)
        sampling_suite(client, check)
        ignore_suite(client, check)
        edit_file_suite(client, check)
    finally:
        client.tool("lua_exec", {"code": "require('agent-nvim').config.review_via_client = false"}, id=199)
        for path in SCRATCH_FILES:
            if os.path.exists(path):
                os.remove(path)


if __name__ == "__main__":
    sys.exit(main(run))
