# webhook mock receiver(15 增强): 每批通知带 received_at epoch, 供 MTTN 计时
# POST /notify  -> 记录 {received_at, receiver, alerts:[...]} 到 /data/notifications.jsonl
# GET  /dump    -> 全部记录   GET /reset -> 清空
import json
import time
import http.server
import socketserver

LOG = "/data/notifications.jsonl"


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/notify":
            self.send_response(404)
            self.end_headers()
            return
        n = int(self.headers.get("Content-Length", 0))
        try:
            rec = json.loads(self.rfile.read(n).decode())
        except ValueError:
            rec = {"raw": "unparseable"}
        rec["received_at"] = time.time()   # MTTN 计时锚点: 通知到达时刻
        with open(LOG, "a") as f:
            f.write(json.dumps(rec) + "\n")
        self.send_response(200)
        self.end_headers()

    def do_GET(self):
        if self.path == "/dump":
            try:
                data = open(LOG).read()
            except FileNotFoundError:
                data = ""
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.end_headers()
            self.wfile.write(data.encode())
        elif self.path == "/reset":
            open(LOG, "w").close()
            self.send_response(200)
            self.end_headers()
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, *args):
        pass


socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("0.0.0.0", 9094), Handler) as httpd:
    httpd.serve_forever()
