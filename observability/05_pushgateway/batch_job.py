"""pyshop 批任务示例：把"跑过了、跑成没有、跑了多久"推给 pushgateway。

用法：
    python3 batch_job.py            # 成功路径：success=1，退出码 0
    python3 batch_job.py --fail     # 失败路径：success=0，退出码 1

语义陷阱（本实验的教学核心）：
pushgateway 是"中转站"不是消息队列——同一 job+grouping_key 的新推送
覆盖旧值，旧值不会自己消失；任务停了指标还在，读的人会把"最后一次
推送"当成"当前状态"。所以失败必须显式推 success=0，且定期用 DELETE API
清理（实测：pushgateway 各版本都没有 TTL 旗标，不存在自动过期）。

另一个必守的顺序：**先 set、后 push**——push_to_gateway 把 registry
当前值序列化后 POST，set 放在 push 之后等于推了个空值。
"""

import sys
import time

from prometheus_client import CollectorRegistry, Gauge, push_to_gateway

PUSHGATEWAY = "localhost:9093"
JOB_NAME = "pyshop-batch"


def main() -> int:
    fail = "--fail" in sys.argv
    registry = CollectorRegistry()
    last_success = Gauge(
        "pyshop_batch_last_success",
        "1 = 上次批任务成功，0 = 失败",
        registry=registry,
    )
    duration = Gauge(
        "pyshop_batch_duration_seconds",
        "上次批任务耗时",
        registry=registry,
    )

    start = time.time()
    # 模拟批任务：失败路径跑得短一点，成功路径 1 秒
    time.sleep(0.3 if fail else 1.0)
    elapsed = time.time() - start

    # 先 set 后 push（顺序不能反，理由见模块 docstring）
    last_success.set(0 if fail else 1)
    duration.set(elapsed)
    push_to_gateway(
        PUSHGATEWAY,
        job=JOB_NAME,
        grouping_key={"task": "nightly-report"},
        registry=registry,
    )
    print(f"已推送: success={'0' if fail else '1'} duration={elapsed:.2f}s")
    return 1 if fail else 0


if __name__ == "__main__":
    sys.exit(main())
