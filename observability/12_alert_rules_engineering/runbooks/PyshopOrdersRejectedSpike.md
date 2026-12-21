# Runbook: PyshopOrdersRejectedSpike

**severity**: 见告警规则 ｜ **影响**: pyshop-api 教学 SUT

## 现象
告警 `PyshopOrdersRejectedSpike` firing——检查 expr 中的阈值条件与当前指标值。

## 排查
1. `kubectl -n imgsec-demo get pods` 确认应用存活；
2. Grafana 黄金四信号面板定位是错误/延迟/流量/饱和哪一类；
3. 若为 5xx 类：查应用日志最近的异常堆栈。

## 处置
按 `runbook_url` 对应的告警 expr 决定：扩容 / 回滚最近变更 / 联系应用负责人。
本 runbook 为教学占位——真实系统的 runbook 需写明具体命令与升级路径。
