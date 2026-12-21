# 26 · 可编程基数 exporter —— 基数炸弹的单一故障源
# /metrics      输出 N 条恒定计数器序列 synth_card_<i>_total 1
# /control?series=N    切换序列数(默认 300; 炸弹=5000)
# 无第三方依赖, Content-Type 显式 text/plain(P3.x 校验)
import http.server
from urllib.parse import urlparse, parse_qs

STATE = {"series": 300}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/metrics":
            n = STATE["series"]
            body = "".join(f"synth_card_{i}_total 1\n" for i in range(n)).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.end_headers()
            self.wfile.write(body)
        elif self.path.startswith("/control"):
            q = parse_qs(urlparse(self.path).query)
            try:
                STATE["series"] = max(0, int(q.get("series", ["300"])[0]))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(f"series -> {STATE['series']}\n".encode())
            except ValueError:
                self.send_response(400)
                self.end_headers()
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
