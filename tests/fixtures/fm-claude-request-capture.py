#!/usr/bin/env python3
"""Capture-only stand-in for the Claude API: record each /v1/messages request body, answer 529.

usage: fm-claude-request-capture.py <port-file> <capture-file> [--answer]

Binds an ephemeral loopback port, writes it to <port-file>, appends one JSON request body per
line to <capture-file>, and never contacts a model, so a run costs no tokens.
--answer streams a fixed synthetic response with a known token count.
"""
import http.server
import json
import sys

port_file, capture_file = sys.argv[1], sys.argv[2]
answer = sys.argv[3:] == ["--answer"]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        if "/v1/messages" in self.path and "count_tokens" not in self.path:
            with open(capture_file, "ab") as out:
                out.write(body.replace(b"\n", b" ") + b"\n")
            if answer:
                self.stream_answer(json.loads(body)["model"])
                return
        reply = b'{"type":"error","error":{"type":"overloaded_error","message":"capture only"}}'
        self.send_response(529)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    def stream_answer(self, model):
        events = [
            {"type": "message_start", "message": {
                "id": "msg_fixture", "type": "message", "role": "assistant",
                "model": model, "content": [], "stop_reason": None, "stop_sequence": None,
                "usage": {"input_tokens": 50000, "output_tokens": 0},
            }},
            {"type": "content_block_start", "index": 0,
             "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": 0,
             "delta": {"type": "text_delta", "text": "Synthetic answer"}},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None},
             "usage": {"output_tokens": 3}},
            {"type": "message_stop"},
        ]
        reply = "".join(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n"
                        for event in events).encode()
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("content-length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    do_GET = do_POST


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w") as out:
    out.write(str(server.server_address[1]))
server.serve_forever()
