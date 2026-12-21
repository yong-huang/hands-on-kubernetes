# 24 · 合成序列源: 恒定计数器(双写一致性对拍的公共源)
# 每 5s 自增一次: round-robin 之外由抓取节拍决定 —— 数值单调可对拍
import json
import http.server

STATE = {"n": 0}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/metrics":
            STATE["n"] += 1
            body = f"synth_remote_counter {STATE['n']}\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/healthz":
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok\n")
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, *a):
        pass


http.server.HTTPServer(("0.0.0.0", 9101), Handler).serve_forever()
