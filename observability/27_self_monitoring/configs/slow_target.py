# 27 · 慢 target 故障源: /metrics 故意睡 2.5s —— 抓取超时(timeout 2s)
# scrape_duration_seconds 仍会被记录(≈timeout 值), 慢抓取告警有实测素材
import time
import http.server


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/metrics":
            time.sleep(2.5)   # > scrape_timeout(2s) —— 每次抓取都以超时告终
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.end_headers()
            self.wfile.write(b"slow_metric 1\n")
        elif self.path == "/healthz":
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok\n")
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, *a):
        pass


http.server.HTTPServer(("0.0.0.0", 9102), Handler).serve_forever()
