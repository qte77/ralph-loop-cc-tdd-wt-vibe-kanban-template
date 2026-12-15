#!/usr/bin/env python3
"""Fake Messages API on localhost, to test which CLI flags are honoured at no cost.

Usage: fake_api.py PORT SCRIPT_JSON LOG_JSONL
SCRIPT_JSON: {"calls": [{"name": "Bash", "input": {...}}, ...], "output_tokens": N}
The Nth request of a conversation gets the Nth tool call; after the last one, plain text.
"""
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port, script_path, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
script = json.load(open(script_path))


def results(messages):
    out = []
    for m in messages:
        if isinstance(m.get("content"), list):
            out += [b for b in m["content"] if b.get("type") == "tool_result"]
    return out


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        self.send_response(200)
        self.end_headers()

    do_HEAD = do_GET

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        if "messages" not in self.path or "count_tokens" in self.path:
            data = b'{"input_tokens": 1}'
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.end_headers()
            self.wfile.write(data)
            return
        res = results(body.get("messages", []))
        with open(log_path, "a") as f:
            f.write(json.dumps({
                "model": body.get("model"),
                "tools": [t.get("name") for t in body.get("tools", [])],
                "results": res,
                "system": json.dumps(body.get("system", "")),
                "messages": json.dumps(body.get("messages", "")),
            }) + "\n")
        time.sleep(script.get("sleep", 0))
        n = len(res)
        call = script["calls"][n] if n < len(script["calls"]) and body.get("tools") else None
        usage = {"input_tokens": 10, "output_tokens": script.get("output_tokens", 10),
                 "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}
        if call:
            block = {"type": "tool_use", "id": f"toolu_{n:024d}", "name": call["name"], "input": {}}
            delta = {"type": "input_json_delta", "partial_json": json.dumps(call["input"])}
            stop = "tool_use"
        else:
            block = {"type": "text", "text": ""}
            delta = {"type": "text_delta", "text": "FINAL-TEXT"}
            stop = "end_turn"
        msg = {"id": f"msg_{time.time_ns()}", "type": "message", "role": "assistant", "model": body.get("model"),
               "content": [], "stop_reason": None, "stop_sequence": None, "usage": {**usage, "output_tokens": 1}}
        if not body.get("stream"):
            content = {**block, "input": call["input"]} if call else {"type": "text", "text": "FINAL-TEXT"}
            data = json.dumps({**msg, "content": [content], "stop_reason": stop, "usage": usage}).encode()
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.end_headers()
            self.wfile.write(data)
            return
        events = [
            ("message_start", {"message": msg}),
            ("content_block_start", {"index": 0, "content_block": block}),
            ("content_block_delta", {"index": 0, "delta": delta}),
            ("content_block_stop", {"index": 0}),
            ("message_delta", {"delta": {"stop_reason": stop, "stop_sequence": None}, "usage": usage}),
            ("message_stop", {}),
        ]
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()
        for name, data in events:
            self.wfile.write(f"event: {name}\ndata: {json.dumps({'type': name, **data})}\n\n".encode())
        self.wfile.flush()


ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
