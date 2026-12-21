# =============================================================================
# 30 · 终极串联 mega-emitter —— 六类故障的单一故障源
# /control 开关: ratio=0.05|0.9 / missing=on|off / delay=on|off / series=N
# /metrics 按开关形态输出(样本数按 series, 错误率按 ratio, missing 时省略指标,
# delay 时先睡 2.5s —— 抓取成功但 duration 超 1s, 供慢抓取告警)
# =============================================================================
import http.server
import time
from urllib.parse import urlparse, parse_qs

STATE = {"ratio": 0.05, "missing": False, "delay": False, "series": 50}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/metrics":
            if STATE["delay"]:
                time.sleep(2.5)   # > 慢抓取告警线(1s), < 超时(3s) —— 抓取成功但慢
            lines = []
            if not STATE["missing"]:
                lines.append("synth_metric 1")
            lines.append(f"synth_error_ratio {STATE['ratio']}")
            n = STATE["series"]
            lines += [f"synth_card_{i}_total 1" for i in range(n)]
            body = ("\n".join(lines) + "\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.end_headers()
            self.wfile.write(body)
        elif self.path.startswith("/control"):
            q = parse_qs(urlparse(self.path).query)
            for k, v in q.items():
                v = v[0]
                if k == "ratio":
                    STATE["ratio"] = float(v)
                elif k == "missing":
                    STATE["missing"] = (v == "on")
                elif k == "delay":
                    STATE["delay"] = (v == "on")
                elif k == "series":
                    STATE["series"] = max(0, int(v))
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps(STATE).encode())
        elif self.path == "/healthz":
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok\n")
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, *a):
        pass


import json
http.server.HTTPServer(("0.0.0.0", 9101), Handler).serve_forever()
