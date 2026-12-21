# =============================================================================
# 15 · 可编程合成 exporter —— 三类故障的单一故障源
#   fault=1  指标劣化: synth_error_ratio 0.0 -> 0.9 (规则阈值 0.5)
#   fault=3  指标消失: synth_metric 停止输出 (absent 哨兵)
#   fault=2  target 宕机: 由脚本 docker compose stop/exporter 实现 (up==0)
# 控制口: GET /control?fault=<n>&state=on|off   指标口: GET /metrics
# 无第三方依赖 —— stdlib http.server, Content-Type 显式 text/plain(P3.x 校验)
# =============================================================================
import http.server
from urllib.parse import urlparse, parse_qs

FAULTS = {"1": False, "3": False}   # fault2(宕机)由容器生命周期控制, 不在此表


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/metrics":
            lines = []
            if not FAULTS["3"]:                     # fault3: 指标消失
                lines.append("synth_metric 1")
            ratio = "0.9" if FAULTS["1"] else "0.0"  # fault1: 指标劣化
            lines.append(f"synth_error_ratio {ratio}")
            lines.append("synth_up 1")
            body = ("\n".join(lines) + "\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.end_headers()
            self.wfile.write(body)
        elif self.path.startswith("/control"):
            q = parse_qs(urlparse(self.path).query)
            f = q.get("fault", [""])[0]
            s = q.get("state", [""])[0]
            if f in FAULTS and s in ("on", "off"):
                FAULTS[f] = (s == "on")
                self.send_response(200)
                self.end_headers()
                self.wfile.write(f"fault {f} -> {FAULTS[f]}\n".encode())
            else:
                self.send_response(400)
                self.end_headers()
                self.wfile.write(b"usage: /control?fault=1|3&state=on|off\n")
        elif self.path == "/healthz":
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok\n")
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, *args):
        pass


http.server.HTTPServer(("0.0.0.0", 9101), Handler).serve_forever()
