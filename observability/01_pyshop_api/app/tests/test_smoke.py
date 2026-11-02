"""pyshop-api 冒烟测试：四种指标类型各验一处，端点全过一遍。

跑法：在 app/ 目录下 `pytest -q`。全部走 fastapi TestClient，
不占端口、不起真实服务，秒级完成。
"""

import time

from fastapi.testclient import TestClient

from main import app

client = TestClient(app)


def _metrics_text() -> str:
    return client.get("/metrics").text


def test_healthz():
    resp = client.get("/healthz")
    assert resp.status_code == 200
    assert resp.text == "ok"


def test_orders_ok_and_rejected_paths():
    """两种业务终态都进 Counter：ok 与 rejected 各 +1。"""
    before_ok = 'pyshop_orders_total{status="ok"}' in _metrics_text()
    assert client.post("/orders", json={"amount": 42.0}).json()["status"] == "ok"
    assert (
        client.post("/orders", json={"amount": -1}).json()["status"] == "rejected"
    )
    after = _metrics_text()
    assert 'pyshop_orders_total{status="rejected"}' in after
    if not before_ok:  # 首次 ok 计数也会出现在文本里
        assert 'pyshop_orders_total{status="ok"}' in after


def test_payment_summary_records_outcome():
    """支付一次（必成功路径 mock 不做，允许 failed），Summary 样本数 +1。"""
    before = _count_sample(_metrics_text(), "pyshop_payment_duration_seconds_count")
    client.post("/payments", json={"amount": 9.9})
    after = _count_sample(_metrics_text(), "pyshop_payment_duration_seconds_count")
    assert after >= before + 1


def test_slow_endpoint_honors_delay():
    """/slow?delay=0.3 的响应耗时必须 >= 0.25s（留 50ms 调度余量）。"""
    start = time.perf_counter()
    resp = client.get("/slow?delay=0.3")
    elapsed = time.perf_counter() - start
    assert resp.status_code == 200
    assert elapsed >= 0.25


def test_jobs_gauge_positive_after_enqueue():
    """/jobs 入队瞬间 Gauge 同步 +1（inc 在 create_task 之前执行）。"""
    client.post("/jobs")
    text = _metrics_text()
    for line in text.splitlines():
        if line.startswith("pyshop_jobs_queue_depth") and not line.startswith("#"):
            assert float(line.split()[-1]) >= 1.0
            break
    else:
        raise AssertionError("pyshop_jobs_queue_depth 未出现在 /metrics")


def test_all_four_metric_types_exposed():
    """清单验收硬指标：四种类型各至少一个 pyshop_ 前缀序列。"""
    text = _metrics_text()
    # Counter：名字以 _total 结尾
    assert "pyshop_http_requests_total" in text
    assert "pyshop_orders_total" in text
    # Histogram：三件套 _bucket / _sum / _count
    assert "pyshop_request_duration_seconds_bucket" in text
    assert "pyshop_request_duration_seconds_sum" in text
    assert "pyshop_request_duration_seconds_count" in text
    # Summary：prometheus_client 只输出 _count/_sum，没有 quantile 序列
    # （Go 客户端才有分位数 Summary——这是实验 07 的对照素材）
    assert "pyshop_payment_duration_seconds_count" in text
    assert "pyshop_payment_duration_seconds_sum" in text
    assert 'pyshop_payment_duration_seconds' in text and 'quantile=' not in text
    # Gauge：瞬时值
    assert "pyshop_jobs_queue_depth" in text


def test_http_counter_middleware_counts_every_request():
    """/orders 打 3 次，中间件计数器对应序列 >=3。

    ⚠️ exposition 文本里标签按字母序排列（endpoint 在 method 前），
    断言必须按真实顺序写——本测试就是这行排序知识的活文档。
    """
    for _ in range(3):
        client.post("/orders", json={"amount": 1})
    value = _sample_value(
        _metrics_text(),
        'pyshop_http_requests_total{endpoint="/orders",method="POST",status="200"}',
    )
    assert value >= 3


# ---------------------------------------------------------------------------
# 小工具：从 exposition 文本里抠样本值（测试专用，不追求通用）
# ---------------------------------------------------------------------------


def _sample_value(text: str, metric_line_prefix: str) -> float:
    for line in text.splitlines():
        if line.startswith(metric_line_prefix):
            return float(line.rsplit(maxsplit=1)[-1])
    return 0.0


def _count_sample(text: str, metric_prefix: str) -> float:
    return _sample_value(text, metric_prefix)
