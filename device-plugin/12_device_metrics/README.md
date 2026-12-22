# 12 · 设备监控：插件侧 Prometheus 指标

## What

指标随事件更新：`fakegpu_healthy`（ListAndWatch 推送后）、`fakegpu_allocated`（Allocate 回调后）、`fakegpu_allocate_duration_ms`（Allocate 处理延迟）。

手写 Prometheus text format（零依赖）——scratch 容器无 client_golang 依赖链，`/metrics` 端口 9101 直接输出文本格式。

| 断言 | 实测 |
|---|---|
| /metrics 三类指标全部可拉 | ✅（port-forward + curl） |

## Quick Start

```bash
./metrics_check.sh all    # build → verify(port-forward + curl) → clean
```
