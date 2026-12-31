"""Tiny stand-in for the three provider APIs. Used by scripts/test.sh."""
import json, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
TEXT = '{"do":"say","text":"नमस्ते"}'
flaky = {"n": 0}
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def fail(self, code, extra=()):
        b = b'{"error":{"message":"mock"}}'
        self.send_response(code)
        for k, v in extra: self.send_header(k, v)
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if "bad" in (self.headers.get("x-api-key", "") + self.headers.get("Authorization", "")): return self.fail(401)
        m = req["model"]
        if m == "redirect": return self.fail(307, [("Location", "/v1/elsewhere")])
        if m == "flaky":
            flaky["n"] += 1
            if flaky["n"] % 2: return self.fail(503)
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.send_header("Connection", "close"); self.end_headers()
        def ev(o):
            raw = ("data: " + json.dumps(o, ensure_ascii=False) + "\r\n\r\n").encode()
            for i in range(0, len(raw), 7): self.wfile.write(raw[i:i+7]); self.wfile.flush()
        parts = [TEXT[i:i+5] for i in range(0, len(TEXT), 5)]
        for i, p in enumerate(parts):
            if m == "drop" and i == 3: return
            if self.path.endswith("/responses"): ev({"type": "response.output_text.delta", "delta": p})
            elif self.path.endswith("/messages"): ev({"type": "content_block_delta", "delta": {"type": "text_delta", "text": p}})
            else: ev({"choices": [{"delta": {"content": p}, "finish_reason": None}]})
            time.sleep(0.002)
        if self.path.endswith("/responses"): ev({"type": "response.completed", "response": {}})
        elif self.path.endswith("/messages"): ev({"type": "message_stop"})
        else: ev({"choices": [{"delta": {}, "finish_reason": "stop"}]})
s = ThreadingHTTPServer(("127.0.0.1", 0), H)
print(s.server_port, flush=True); s.serve_forever()
