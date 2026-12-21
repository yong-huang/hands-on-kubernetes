# =============================================================================
# 23 · trace-emitter —— 无 SDK 依赖的 OTLP/HTTP JSON 手搓发射器
# 每轮产生: ① 3 span 父子链(pyshop-api → pyshop-db → pyshop-cache) POST 到
# jaeger /v1/traces  ② OpenMetrics 指标带 exemplar(trace_id)  ③ 关联日志行
# 三向关联的 trace_id 全部同源 —— 关联断言的地面真值
# =============================================================================
import http.client
import json
import time
import http.server
import uuid

JAEGER_OTLP = ("jaeger", 4318)
STATE = {"emitted": 0, "last_trace": ""}


def hex32():  # traceId 用 32 hex; spanId 需 16 hex(8 字节) —— 本函数按需截取
    return uuid.uuid4().hex


def emit_round():
    trace_id = hex32()
    root_span = hex32()[:16]
    db_span = hex32()[:16]
    now_ns = time.time_ns()
    # 父子链: root → db → cache(各 100ms 量级, 时间戳手工构造)
    spans = [
        {"traceId": trace_id, "spanId": root_span, "name": "POST /orders",
         "kind": "SPAN_KIND_SERVER", "startTimeUnixNano": str(now_ns),
         "endTimeUnixNano": str(now_ns + 200_000_000),
         "attributes": [{"key": "http.method", "value": {"stringValue": "POST"}}],
         "status": {"code": "STATUS_CODE_OK"}},
        {"traceId": trace_id, "spanId": db_span, "parentSpanId": root_span,
         "name": "INSERT orders", "kind": "SPAN_KIND_CLIENT",
         "startTimeUnixNano": str(now_ns + 10_000_000),
         "endTimeUnixNano": str(now_ns + 150_000_000),
         "attributes": [{"key": "db.system", "value": {"stringValue": "postgres"}}],
         "status": {"code": "STATUS_CODE_OK"}},
        {"traceId": trace_id, "spanId": hex32()[:16], "parentSpanId": db_span,
         "name": "cache set", "kind": "SPAN_KIND_CLIENT",
         "startTimeUnixNano": str(now_ns + 160_000_000),
         "endTimeUnixNano": str(now_ns + 180_000_000),
         "attributes": [{"key": "cache.ttl", "value": {"intValue": "30"}}],
         "status": {"code": "STATUS_CODE_OK"}},
    ]
    payload = json.dumps({
        "resourceSpans": [{
            "resource": {"attributes": [
                {"key": "service.name", "value": {"stringValue": "pyshop-api"}}]},
            "scopeSpans": [{"scope": {"name": "trace-emitter"}, "spans": spans}],
        }]
    }).encode()
    with open("/data/last_payload.json", "w") as f:
        f.write(payload.decode())
    conn = http.client.HTTPConnection(*JAEGER_OTLP, timeout=5)
    conn.request("POST", "/v1/traces", body=payload,
                 headers={"Content-Type": "application/json"})
    resp = conn.getresponse()
    resp.read()
    conn.close()
    assert resp.status == 200, f"OTLP push failed: {resp.status} body={resp.read().decode()[:300]}"

    # 关联日志行(地面真值之一, promtail 采集进 loki)
    with open("/logs/corr.log", "a") as f:
        f.write(json.dumps({
            "ts": time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + "Z",
            "level": "info",
            "msg": "order created",
            "trace_id": trace_id,
        }) + "\n")
    STATE["emitted"] += 1
    STATE["last_trace"] = trace_id
    STATE["last_emit_ts"] = f"{time.time():.3f}"   # exemplar ts = 请求真实发生时刻
    return trace_id, root_span, now_ns


class MetricsHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/metrics":
            # OpenMetrics: histogram 样本带 exemplar(trace_id) —— Prometheus
            # OpenMetrics 协议协商后会把 exemplar 与样本同存
            trace_id = STATE["last_trace"] or hex32()
            now_s = STATE.get("last_emit_ts") or f"{time.time():.3f}"
            body = (
                "# HELP pyshop_trace_mark_total trace correlation marker\n"
                "# TYPE pyshop_trace_mark_total counter\n"
                f'pyshop_trace_mark_total{{service="pyshop-api"}} {STATE["emitted"]} # {{trace_id="{trace_id}"}} 1.0 {now_s}\n'
                "# EOF\n"
            ).encode()
            self.send_response(200)
            self.send_header("Content-Type",
                             "application/openmetrics-text; version=1.0.0; charset=utf-8")
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/stats":
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(STATE).encode())
        elif self.path == "/emit":
            trace_id, _, _ = emit_round()
            self.send_response(200)
            self.end_headers()
            self.wfile.write(f'{{"trace_id":"{trace_id}"}}'.encode())
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, *a):
        pass


emit_round()   # 启动即发射一轮, 保证 exemplar 有初始 trace_id
http.server.HTTPServer(("0.0.0.0", 9101), MetricsHandler).serve_forever()
