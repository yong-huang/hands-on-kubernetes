# Runbook: RuleEvalFailures

**severity**: 见告警规则 ｜ **影响**: 教学靶标

## 现象
告警 firing——按 expr 对应的阈值条件定位。

## 排查
1. 检查 expr 相关指标当前值（`/api/v1/query`）;
2. 对照本系列对应实验的演示段定位故障源。

## 处置
按告警 severity 分级处理；本 runbook 为教学占位。
