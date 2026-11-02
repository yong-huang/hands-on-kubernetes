# 🛰️ observability：可观测性三支柱（Prometheus · Loki · Tempo，30 实验）

> 来源：`docs/observability.md` 清单的落地系列。打通指标、日志、追踪三支柱：从给业务打点、写 PromQL、做告警工程，到 K8s 全栈三支柱同屏、SLO 治理与一键交付。与兄弟系列的关系：devops 的 labs/23-25 教过监控栈入门（本系列不重复采集入门），labs 是 kind 与 YAML 前置，本系列前 19 个实验在 docker-compose、20 起进 kind。每实验统一结构：六段式教程 README + `xxx.sh`（apply → observe → clean）+ 架构图双主题 SVG。

进度：**10/30**　██████████░░░░░░░░░░░░（01-10 已真机验收；11-30 排期中）

## 🚀 快速开始

前置：Docker（OrbStack）已启动；Python 3.13；hey 压测（`brew install hey`）。所有命令在仓库根执行。

```bash
# ① 交付贯穿全系列的被测应用 pyshop-api（四种指标类型打点）
cd observability/01_pyshop_api && ./pyshop.sh all

# ② Prometheus 抓取工程（file_sd 动态发现 + relabel 标签注入）
cd ../02_prometheus_scraping && ./prometheus.sh all
```

诚实预期：01 的断言 4 打印队列深度 0 属预期（脚本等后台任务跑完才验）；02 的宿主端口用 9091——宿主 9090 被 Clash 代理的 external-controller 占用，详见 [02 README 的 Q1](02_prometheus_scraping/README.md)。

## 📚 实验总表

| # | 实验 | 一句话产出 | 阶段 | 状态 |
|:--|:--|:--|:--|:--|
| 01 | [pyshop-api SUT](01_pyshop_api/README.md) | 四种指标类型打点的 FastAPI 被测应用，全系列共用 | 采集地基 | ✅ |
| 02 | [Prometheus 抓取工程](02_prometheus_scraping/README.md) | static/file_sd 双路发现 + relabel 注入 env 标签 + promtool 门禁 | 采集地基 | ✅ |
| 03 | [Exporter 全景](03_exporter_panorama/README.md) | 四类 exporter + textfile 通道 + blackbox 三段 relabel，六路抓取 6/6 全 up | 采集地基 | ✅ |
| 04 | [宿主与容器指标](04_host_container_metrics/README.md) | 双账本对照（同挂载点逐字节相等）+ 列表驱动 stats 导出 | 采集地基 | ✅ |
| 05 | [pushgateway 短任务](05_pushgateway/README.md) | 双路径推送 + DELETE 分组路径清理对照（实测无 TTL 旗标） | 采集地基 | ✅ |
| 06 | [PromQL 向量匹配](06_promql_vector_matching/README.md) | 十道查询题自动判分（rate/increase 恒等 + group_left） | PromQL | ✅ |
| 07 | [直方图分位数与 apdex](07_histogram_quantile/README.md) | 已知分布对拍（误差 9.1%）+ apdex 复算 0.882 + 对照结论落盘 | PromQL | ✅ |
| 08 | [子查询与高级函数](08_subquery_advanced/README.md) | 四函数确定性验证（恒速外推 ≈0% / absent 12s） | PromQL | ✅ |
| 09 | [recording rules 分层](09_recording_rules/README.md) | RED 三层 + 8 用例单测 + 三端点等价对拍 | PromQL | ✅ |
| 10 | ⛓️ [指标字典与四信号](10_metric_dictionary/README.md) | diff=0 治理口径 + 四信号 12 查询落盘 JSON | PromQL | ✅ |
| 11 | Alertmanager 路由抑制 | route 树 + 抑制/静默 + webhook mock 断言 | 告警 | 🚧 |
| 12 | 告警规则工程 | ≥10 条规则 promtool test + firing 时间窗断言 | 告警 | 🚧 |
| 13 | 通知渠道与模板 | mailhog 邮件内容三要素断言 | 告警 | 🚧 |
| 14 | 告警质量治理 | 20 target 风暴收口 + 5 问 checklist | 告警 | 🚧 |
| 15 | ⛓️ 端到端告警链路 | 三类故障 MTTD/MTTN 计时落盘 | 告警 | 🚧 |
| 16 | Grafana 面板工程 | 6 种面板 + 3 变量联动断言 | 可视化 | 🚧 |
| 17 | 黄金四信号仪表盘 | 字典一致性 diff + annotation 事件 | 可视化 | 🚧 |
| 18 | 面板即代码 | provisioning 删卷重建 hash 一致 | 可视化 | 🚧 |
| 19 | ⛓️ 三层下钻全景页 | overview→service→instance 链接断言 | 可视化 | 🚧 |
| 20 | kube-prometheus-stack on kind | 镜像预载 + targets 四组全 up | 云原生 | 🚧 |
| 21 | K8s 指标深入 | ksm 对拍 + kubelet cAdvisor + mixin | 云原生 | 🚧 |
| 22 | Loki LogQL 进阶 | 日志↔metrics 双源对拍 ≤5% + 基数治理 | 云原生 | 🚧 |
| 23 | OTel + Tempo 追踪 | ≥3 span 全链路 + trace_id 三向关联 | 云原生 | 🚧 |
| 24 | 长期存储 remote_write | VM 双写一致 + retention 行为断言 | 云原生 | 🚧 |
| 25 | ⛓️ 三支柱同屏 | 三源时间轴对齐 ≤2s + 互跳链接 | 云原生 | 🚧 |
| 26 | TSDB 运维深入 | 磁盘模型 ±30% + 基数炸弹预案 | 治理 | 🚧 |
| 27 | 自监控与容量 | 8 项健康面板 + 慢 target 告警 | 治理 | 🚧 |
| 28 | SLO 工程化 | 4 窗口 burn rate + 燃尽复算 | 治理 | 🚧 |
| 29 | 监控即代码 CI 门禁 | 四类门禁增量执行 + 配置包 hash | 治理 | 🚧 |
| 30 | 🏁 终极串联 | 一键交付 + 6 场景演练 MTTD 报告 | 治理 | 🚧 |

## 🧭 学习路线

六个阶段即六级能力：**采集地基**（01-05，任何服务 30 分钟接入）→ **PromQL 深水**（06-10，黄金信号随口写）→ **告警工程**（11-15，报得准不疲劳）→ **可视化**（16-19，三层下钻 2 分钟定位）→ **云原生三支柱**（20-25，K8s 上 metrics+logs+traces 同屏）→ **运维治理**（26-30，SLO 驱动与一键交付）。⛓️ 是阶段集成点，30 是毕业串联。

## ⚠️ 环境注意事项（实测记录）

- **实验间共用宿主端口 8000/9091**：上一个实验的栈还在跑时，先 `./xxx.sh clean` 再做下一个（容器名与网络已按 compose 项目前缀自动隔离，直接换实验不会再撞名——2026-11 实测修复）。

- **宿主端口 9090 被 Clash 占用**：external-controller 默认监听它，Prometheus 映射为 9091（实验 02 实测踩坑）。
- **gcr.io 不可达**：cAdvisor 独立镜像拉不到，实验 04 用 `docker stats`→textfile 替代，实验 21 用 kubelet 内置 cAdvisor。
- **node-exporter 采集边界**：OrbStack 环境采的是 Linux VM 不是 macOS 宿主，实验 04 有语义声明。
- **镜像 13 张已实测缓存**：Prometheus/Alertmanager/Grafana/Loki/Tempo/pushgateway/blackbox/postgres-exporter/redis_exporter/mailhog/VictoriaMetrics/OTel collector/promtail；docker.io 偶发 EOF 重试即过。
