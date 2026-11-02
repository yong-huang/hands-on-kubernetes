"""pyshop-api —— 可观测性系列的统一被观测对象（SUT）。

设计目标只有一个：让四种 Prometheus 指标类型（Counter / Gauge /
Histogram / Summary）各自有一个"天然长在这个业务上"的落点，而不是
为了凑数硬加：

- Counter  pyshop_http_requests_total   中间件统计每个请求（只增不减）
- Counter  pyshop_orders_total          下单结果 ok / rejected 两种终态
- Counter  pyshop_payments_total        支付结果 ok / failed
- Gauge    pyshop_jobs_queue_depth      后台任务队列深度（可增可减）
- Histogram pyshop_request_duration_seconds  请求耗时分桶（bucket 可聚合）
- Summary  pyshop_payment_duration_seconds   支付耗时分位数（客户端预算好）

标签只保留 endpoint / method / status 这类低基数维度——高基数标签
（比如把用户 ID 放进 label）会让时序数量爆炸，是第 22 个实验要治理的
反面教材，这里从第一行代码就守住。

启动：uvicorn main:app --host 0.0.0.0 --port 8000
验收：curl localhost:8000/metrics | grep '^pyshop_'
"""

from __future__ import annotations

import asyncio
import random
import time
from contextlib import asynccontextmanager

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse, PlainTextResponse
from prometheus_client import (
    CONTENT_TYPE_LATEST,
    Counter,
    Gauge,
    Histogram,
    Summary,
    generate_latest,
)

# ---------------------------------------------------------------------------
# 指标定义：名字以 pyshop_ 开头（把业务域写进前缀，跨团队不撞车），
# 单位放名字尾部（_seconds / _total 是 Prometheus 约定俗成的后缀约定）。
# ---------------------------------------------------------------------------

# Counter：只增不减的计数器。中间件里统一打点，记录"发生过多少次"。
HTTP_REQUESTS = Counter(
    "pyshop_http_requests_total",
    "Total HTTP requests handled",
    ["method", "endpoint", "status"],
)
ORDERS_TOTAL = Counter(
    "pyshop_orders_total",
    "Total orders created, by outcome",
    ["status"],  # ok / rejected
)
PAYMENTS_TOTAL = Counter(
    "pyshop_payments_total",
    "Total payment attempts, by outcome",
    ["status"],  # ok / failed
)

# Gauge：瞬时值，可增可减。后台任务队列深度是它最经典的落点之一。
JOBS_QUEUE_DEPTH = Gauge(
    "pyshop_jobs_queue_depth",
    "Current number of background jobs in flight",
)

# Histogram：服务端分桶，事后可以用 histogram_quantile 算任意分位数。
# bucket 边界要覆盖业务的正常分布并留出慢请求空间——这里上限 30s，
# 是为了让 /slow?delay= 注入的慢请求也能落进最后一个桶。
REQUEST_DURATION = Histogram(
    "pyshop_request_duration_seconds",
    "Request latency in seconds",
    ["endpoint"],
    buckets=(0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0),
)

# Summary：进程内流式统计，只输出 _count 与 _sum。
# ⚠️ 与 Go 客户端不同，prometheus_client 的 Summary **不支持 quantiles
# 参数**（实测 TypeError：签名里根本没有这个 kwarg）——分位数序列在
# Python 客户端里只有 Histogram 一条路。这个差异本身就是实验 07 的
# 对照素材：Summary 的 _sum/_count 能跨实例相加，quantile 不能。
PAYMENT_DURATION = Summary(
    "pyshop_payment_duration_seconds",
    "Payment processing latency",
    ["outcome"],
)

# 内存态业务数据：演示用，进程重启即清零——真实业务这里应是数据库。
_ORDERS: list[dict] = []


@asynccontextmanager
async def _lifespan(app: FastAPI):
    # lifespan 钩子里不做指标操作，只打印启动横幅，方便实验脚本 grep。
    print("pyshop-api started, metrics at /metrics", flush=True)
    yield


app = FastAPI(title="pyshop-api", version="0.1.0", lifespan=_lifespan)


@app.middleware("http")
async def _metrics_middleware(request: Request, call_next):
    """每个请求统一经过这里：耗时进 Histogram，次数进 Counter。

    endpoint 标签取路由路径（全是静态路径，基数恒定）；
    /metrics 自身也计数，但因为抓取周期固定，增量是可预期噪声，
    实验 02 的断言都带 endpoint 标签绕开它。
    """
    start = time.perf_counter()
    status = "500"
    try:
        response = await call_next(request)
        status = str(response.status_code)
        return response
    except HTTPException as exc:  # FastAPI 的 HTTPException 不会进 call_next 返回值
        status = str(exc.status_code)
        raise
    finally:
        elapsed = time.perf_counter() - start
        endpoint = request.url.path
        REQUEST_DURATION.labels(endpoint=endpoint).observe(elapsed)
        HTTP_REQUESTS.labels(
            method=request.method, endpoint=endpoint, status=status
        ).inc()


@app.exception_handler(HTTPException)
async def _http_exception_handler(request: Request, exc: HTTPException):
    # 让 HTTPException 也走 JSONResponse，同时保证中间件能拿到真实状态码。
    return JSONResponse({"detail": exc.detail}, status_code=exc.status_code)


@app.post("/orders")
async def create_order(body: dict):
    """下单。amount<=0 判 rejected（业务终态，不算 HTTP 错误）。

    这样设计的动机：业务失败也是有效的"事件"，Counter 用 status 标签
    分开两种终态，错误率一条查询就能算：
        rate(pyshop_orders_total{status="rejected"}[5m])
    """
    amount = float(body.get("amount", 0))
    if amount <= 0:
        ORDERS_TOTAL.labels(status="rejected").inc()
        return JSONResponse({"status": "rejected", "reason": "amount<=0"})
    order = {"id": len(_ORDERS) + 1, "amount": amount}
    _ORDERS.append(order)
    ORDERS_TOTAL.labels(status="ok").inc()
    return JSONResponse({"status": "ok", "order": order})


@app.post("/payments")
async def create_payment(body: dict):
    """支付。真实耗时被 Summary 记录；10% 概率失败（对照 failed 路径）。"""
    outcome = "failed" if random.random() < 0.1 else "ok"
    with PAYMENT_DURATION.labels(outcome=outcome).time():
        # 模拟支付网关耗时：100~400ms，让 0.5/0.9/0.99 分位有区分度
        await asyncio.sleep(random.uniform(0.1, 0.4))
        if outcome == "failed":
            PAYMENTS_TOTAL.labels(status="failed").inc()
            return JSONResponse({"status": "failed", "reason": "gateway timeout"})
        PAYMENTS_TOTAL.labels(status="ok").inc()
        return JSONResponse({"status": "ok", "paid": float(body.get("amount", 1))})


@app.get("/slow")
async def slow_endpoint(delay: float = 1.0):
    """延迟注入端点：?delay= 秒（上限 30s），供分位数实验控制流量分布。

    histogram_quantile 的正确性验证全靠它——把 delay 分布设计成已知，
    理论 P95 就可手工算出，与查询结果对拍。
    """
    delay = max(0.0, min(delay, 30.0))
    await asyncio.sleep(delay)
    return {"status": "ok", "delayed_for": delay}


@app.post("/jobs")
async def enqueue_job():
    """投递后台任务：队列深度 Gauge 先 +1，任务跑完 -1。

    Gauge 的意义在于"此刻有多少"，压测期间反复查询能看到起伏。
    """
    JOBS_QUEUE_DEPTH.inc()

    async def _run() -> None:
        await asyncio.sleep(random.uniform(1.0, 3.0))
        JOBS_QUEUE_DEPTH.dec()

    asyncio.create_task(_run())
    return {"status": "queued"}


@app.get("/healthz")
async def healthz():
    # 探活端点刻意不带业务逻辑——blackbox-exporter（实验 03）盯的就是它。
    return PlainTextResponse("ok")


@app.get("/metrics")
async def metrics():
    # generate_latest 输出 Prometheus 文本格式；CONTENT_TYPE_LATEST 带
    # 版本头，抓取端靠它判断格式。
    return PlainTextResponse(generate_latest(), media_type=CONTENT_TYPE_LATEST)


if __name__ == "__main__":  # pragma: no cover
    import uvicorn

    uvicorn.run(app, host="0.0.0.0", port=8000)
