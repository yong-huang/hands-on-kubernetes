# webhook mock receiver: 记录 alertmanager 发来的每次通知 (一行一个批次)
# POST /notify  -> 追加通知 JSON 到 /data/notifications.jsonl
# GET  /dump    -> 返回全部记录 (供脚本断言)
# GET  /reset   -> 清空记录 (每个演示步骤开头重置)
import json
import http.server
import os
import socketserver

LOG = "/data/notifications.jsonl"


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/notify":
            self.send_response(404)
            self.end_headers()
            return
        n = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(n).decode()
        with open(LOG, "a") as f:
            f.write(body.strip() + "\n")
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
        pass  # 静默访问日志 (断言只看 jsonl)


socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("0.0.0.0", 9094), Handler) as httpd:
    httpd.serve_forever()
