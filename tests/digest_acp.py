"""Deterministic ACP peer for the digest's stdio integration test."""

import json
import sys


def send(**fields):
    print(json.dumps({"jsonrpc": "2.0", **fields}), flush=True)


for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request or "method" not in request:
        continue
    method = request["method"]
    if method == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {}, "authMethods": []}
    elif method == "session/new":
        result = {"sessionId": "wiki-test"}
    elif method == "session/prompt":
        scenario = sys.argv[1] if len(sys.argv) > 1 else "success"
        if scenario == "exit":
            sys.exit(1)
        if scenario == "timeout":
            continue
        if scenario == "cancel":
            send(id=request["id"], result={"stopReason": "cancelled"})
            continue
        if scenario == "permission":
            send(id="permit", method="session/request_permission", params={
                "sessionId": "wiki-test",
                "toolCall": {"toolCallId": "test", "title": "Write", "kind": "edit"},
                "options": [{"optionId": "no", "name": "Reject", "kind": "reject_once"}],
            })
            continue
        prompt = request["params"]["prompt"][0]["text"]
        primary = json.loads(prompt.split("\n\n", 1)[1])[0]
        quote = primary["title"]
        claim = {"topic": "ACP", "text": quote,
                 "evidence": [{"id": primary["id"], "quote": quote}]}
        reply = json.dumps({"claims": [claim], "entities": []})
        for chunk in (reply[:9], reply[9:]):
            send(method="session/update", params={
                "sessionId": "wiki-test",
                "update": {"sessionUpdate": "agent_message_chunk",
                           "content": {"type": "text", "text": chunk}},
            })
        result = {"stopReason": "end_turn"}
    elif method == "session/list":
        result = {"sessions": []}
    else:
        send(id=request["id"], error={"code": -32601, "message": method})
        continue
    send(id=request["id"], result=result)
