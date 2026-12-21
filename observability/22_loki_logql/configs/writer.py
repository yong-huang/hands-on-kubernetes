# 22 · 确定性日志发生器: 1 行/秒 JSON 结构化日志 + /stats 自报计数
# 自报计数是双源对拍的"地面真值": LogQL 统计 vs 发生器自报, 差 ≤5%
# endpoint 固定 3 个(低基数), status 大头 2xx + 一成 5xx, trace_id 每行唯一
import json
import random
import time
import http.server
import uuid

CHECK_EVERY = 30

LOG = "/logs/app.log"
STATE = {"emitted": 0, "errors": 0}
ENDPOINTS = ["/orders", "/payments", "/items"]
random.seed(20261222)


def emit_one():
    global CHECK_EVERY
    status = 500 if random.random() < 0.1 else 200
    line = json.dumps({
        "ts": time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + f".{int(time.time()*1000)%1000:03d}Z",
        "endpoint": random.choice(ENDPOINTS),
        "status": status,
        "trace_id": uuid.uuid4().hex[:16],
    })
    with open(LOG, "a") as f:
        f.write(line + "\n")
    STATE["emitted"] += 1
    if status >= 500:
        STATE["errors"] += 1
    # 每 30 行写检查点: 计数的"地面真值"随日志流一起走, 对拍可取任意过去时刻的读数
    CHECK_EVERY -= 1
    if CHECK_EVERY == 0:
        CHECK_EVERY = 30
        cp = json.dumps({
            "ts": time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + ".000Z",
            "kind": "checkpoint",
            "emitted": STATE["emitted"],
            "errors": STATE["errors"],
        })
        with open(LOG, "a") as f:
            f.write(cp + "\n")


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/stats":
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(STATE).encode())
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, *a):
        pass


import threading

def loop():
    while True:
        emit_one()
        time.sleep(1)


threading.Thread(target=loop, daemon=True).start()
http.server.HTTPServer(("0.0.0.0", 9102), Handler).serve_forever()
