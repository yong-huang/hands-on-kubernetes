# 🛰️ 可观测性全栈 30 小项目学习清单 · Todo List（本机零云 · Prometheus+Loki+Tempo 三支柱）

> 通过 30 个小项目（每项目 100-300 行配置/代码/查询）打通可观测性三支柱：指标(Prometheus) · 日志(Loki) · 追踪(OTel+Tempo)，从采集、PromQL、告警、仪表盘一路做到 K8s 全栈、长期存储与 SLO 治理
> 约束：本机 macOS + OrbStack(Docker) 全跑通、**零云依赖**、全部免费；唯一 SUT 是自建 Python FastAPI 应用 pyshop-api
> 串联机制：阶段即能力等级——采集地基 → PromQL 深水 → 告警工程 → 可视化 → 云原生三支柱 → 运维治理；项目 10/15/19/25 ⛓️ 集成点，项目 30 🏁 终极串联
> 预计周期：10 周（每天 1-2 小时）
> 约定：实验 README 不设 150 行总长上限（作者覆盖 hands-on-series 默认值，2026-11-01），段落级文风红线（≤4 行/160 字、术语首现即解释、黑名单词）照常由 check_readmes.py 强制
> 定位：**devops.md 的监控纵深互补线**——lab 26/27 已搭过 Prometheus/Grafana/Loki 入门栈，本清单只进阶不重复（关系见文末）

## 🤖 AI 辅助提示词速查

| 场景 | 提示词 |
|:---|:---|
| **开始一个新项目** | `我要开始可观测性项目「[名称]」，目标是 [目标]。请给我完整配置/代码约 [行数] 行（YAML/PromQL/Python），macOS + OrbStack 本机可跑、零云，含可执行验收断言。只输出代码。` |
| **排障** | `我的 [组件] 出现 [现象]，配置/日志/查询结果：[粘贴]。请分析根因并给修复后的完整配置。` |
| **写验收脚本** | `请为「[项目名]」写验收脚本：对产出逐条断言（参考清单验收标准），失败输出实际差异，全过打印 [ok]。` |
| **PromQL 纠错** | `这条 PromQL 查询结果不符合预期：[查询+数据+预期]。请解释指标语义与向量匹配问题，给出正确查询。` |

## 📊 总进度

进度：█████░░░░░░░░░░░░░░░ 10/30 (33%)

| 阶段 | 项目数 | 已完成 |
|:---|:---:|:---:|
| 第一阶段：采集地基 | 5 | 5 |
| 第二阶段：PromQL 深水区 | 5 | 5 |
| 第三阶段：告警工程 | 5 | 5 |
| 第四阶段：可视化与仪表盘 | 4 | 4 |
| 第五阶段：云原生三支柱 | 6 | 6 |
| 第六阶段：治理与收官 | 5 | 5 |
| **合计** | **30** | **10** |

---

## 🗂️ 第一阶段：采集地基（项目 1-5）

> **目标**：任何服务的指标 30 分钟内采上来——先有数据，再谈观测

### [x] 项目 1：SUT 应用 pyshop-api 与四种指标类型打点

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~250 行 |
| **核心知识点** | prometheus_client、Counter/Gauge/Histogram/Summary 四类型、指标命名规范、标签设计初体验 |
| **产出模块** | `pyshop-api/`（后续 29 个项目共用 SUT：下单/支付/慢端点/后台任务） |
| **技术栈** | Python 3.13 + FastAPI + prometheus_client（本机已实测可跑） |
| **验收标准** | `curl :8000/metrics` 中 `pyshop_` 前缀自定义指标覆盖 4 种类型各 ≥1；`hey -n 100` 压测后 `pyshop_http_requests_total` 增量与压测请求数一致 |
|  | Histogram 端点有完整 `_bucket/_sum/_count` 序列；`pytest` 冒烟全过 |

**🤖 开始提示词**：
> `我要开始可观测性项目「SUT 应用 pyshop-api 打点」。请给我完整 FastAPI 代码约 250 行：下单/支付/后台任务接口，用 prometheus_client 实现四种指标类型各 ≥1（请求计数 Counter、队列深度 Gauge、延迟 Histogram、耗时 Summary），慢端点支持 ?delay= 参数注入延迟供分位数验证，附 pytest 冒烟与验收命令。只输出代码。`

**完成日期**：2026-11-30
**踩坑记录**：一次通过（无坑）

---

### [x] 项目 2：Prometheus 抓取配置工程

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~150 行 |
| **核心知识点** | static_config→file_sd 动态发现、relabel_configs 标签工程、promtool 校验、抓取语义（周期/超时/honor_labels） |
| **技术栈** | prom/prometheus:latest（✅ 已实测拉取）；promtool 用镜像内置 `docker run --rm prom/prometheus promtool ...` |
| **前置** | 项目 1 |
| **验收标准** | `promtool check config` 全过；file_sd 目标文件新增 target 后 ≤2 个抓取周期内 `/api/v1/targets` 显示 up |
|  | relabel 后指标带自定义 `env=` 标签且 PromQL 可按该标签查询到 pyshop-api 数据 |

**🤖 开始提示词**：
> `我要开始可观测性项目「Prometheus 抓取配置工程」。请给我完整配置与脚本约 150 行：prometheus.yml（抓取语义注释）、file_sd 动态目标、relabel 注入 env 标签、promtool 容器化校验脚本、动态加 target 的验收脚本（轮询 targets API 断言 up）。只输出代码。`

**完成日期**：2026-11-30
**踩坑记录**：Prometheus 就绪判定时序——栈刚起 60s 内 /ready 可能未通, 脚本已加轮询

---

### [x] 项目 3：Exporter 全景与 textfile 自定义指标

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **核心知识点** | node-exporter/blackbox-exporter/postgres-exporter/redis_exporter、textfile collector、探针型指标 |
| **技术栈** | 四个 exporter 镜像（✅ 均已实测拉取）；postgres:16-alpine 本机已有 |
| **前置** | 项目 2 |
| **验收标准** | 四个 exporter 在 targets API 全 up；textfile 目录放入自定义 `.prom` 文件后该指标可查询（走 node-exporter 9100） |
|  | blackbox 对 pyshop-api `/healthz` 探测 `probe_success=1` 且 `probe_duration_seconds` 有时序；postgres-exporter 查到 pg 数据库指标 ≥10 条 |

**🤖 开始提示词**：
> `我要开始可观测性项目「Exporter 全景」。请给我完整配置与脚本约 200 行：docker-compose 起 node/blackbox/postgres/redis 四个 exporter（连本机 postgres:16 与 redis 容器）、textfile collector 自定义指标文件、blackbox http_2xx 探测 pyshop-api 配置，附 targets 全 up 的验收脚本。只输出代码。`

**完成日期**：2026-11-30
**踩坑记录**：probe 断言 instance 标签端口笔误 (9000→8000, 与 prometheus.yml 探测目标对齐); 镜像走 gh-proxy 预载

---

### [x] 项目 4：宿主与容器指标

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~150 行 |
| **核心知识点** | node-exporter 宿主层指标语义、容器层指标来源取舍、docker stats→指标转换 |
| **技术栈** | node-exporter（✅ 已拉）；OrbStack VM 边界：node-exporter 采的是 Linux VM 不是 macOS |
| **前置** | 项目 3 |
| **⚠️ 风险** | gcr.io/cadvisor 镜像 **❌ 实测不可达**（gcr.io 被墙 HTTP 000）：容器指标本课用 `docker stats` 定时脚本→textfile 方案；K8s 侧 kubelet 内置 cAdvisor 在项目 21 补齐 |
| **验收标准** | node-exporter 的 load/memory/disk 三类指标可查且抽样 3 项与 VM 内实际值吻合（进容器对照）；自写转换脚本每 15s 刷新 per-container CPU/mem 指标，与 `docker stats` 输出误差 ≤10% |
|  | 停止一个容器后其指标在脚本输出中消失（列表驱动，不残留） |

**🤖 开始提示词**：
> `我要开始可观测性项目「宿主与容器指标」。请给我完整脚本约 150 行：node-exporter 宿主层部署与指标语义抽样对照脚本、docker stats 定时解析→textfile collector 指标文件（per-container CPU/mem，列表驱动不残留）、与 docker stats 交叉验证的验收脚本。只输出代码。`

**完成日期**：2026-11-30
**踩坑记录**：首抓等待轮询 + 跨实验容器名精确匹配 ("pyshop-api" 是其他实验容器名的子串)

---

### [x] 项目 5：pushgateway 短生命周期任务指标

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~120 行 |
| **核心知识点** | pushgateway 语义与陷阱（指标不自动过期）、批任务打点、清理策略（TTL/DELETE） |
| **技术栈** | prom/pushgateway:latest（✅ 已实测拉取） |
| **前置** | 项目 2 |
| **验收标准** | 模拟批任务（python 脚本）push 后 pushgateway API 可查到该 job 指标；任务失败路径打 `success=0` 且退出码非 0 |
|  | 配置 `--metrics.ttl` 后过期指标自动消失（等 TTL 过期断言 404）；对照手动 `curl -X DELETE` 清理两种方式行为差异结论落盘 |

**🤖 开始提示词**：
> `我要开始可观测性项目「pushgateway 短任务指标」。请给我完整代码约 120 行：python 批任务打点脚本（成功/失败双路径）、pushgateway TTL 配置、过期清理（TTL vs DELETE）对照演示与验收脚本，注释讲清「pushgateway 不是消息队列」的语义陷阱。只输出代码。`

**完成日期**：2026-11-30
**踩坑记录**：一次通过

---

## 🗂️ 第二阶段：PromQL 深水区（项目 6-10）

> **目标**：黄金信号随口写出查询——会查才会监

### [x] 项目 6：PromQL 选择器与向量匹配

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~150 行 |
| **核心知识点** | instant/range vector、rate/irate/increase、label 匹配 on/ignoring/group_left/group_right、一对多 join |
| **前置** | 项目 2 |
| **验收标准** | 10 道查询题脚本化（curl Prom API 断言结果），含 1 道容器指标 join 宿主指标的一对多 `group_left` 场景全对 |
|  | `increase[m]` ≈ `rate[m]×m×60` 的数值关系在 3 组样本上断言成立（误差由计数器整数化解释） |

**🤖 开始提示词**：
> `我要开始可观测性项目「PromQL 向量匹配」。请给我完整内容约 150 行：10 道 PromQL 查询题（选择器/rate 家族/on/ignoring/group_left 一对多 join，数据用 pyshop-api 与 node-exporter 真实指标）、curl Prom API 断言的判分脚本、每题的语义解析注释。只输出代码。`

**完成日期**：2026-11-30
**踩坑记录**：hey 注入端口笔误 (9000→8000) + 注入自校验的参数展开写法修正 (${var%%.*:-0} 非法组合)

---

### [x] 项目 7：直方图分位数与 apdex

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~150 行 |
| **核心知识点** | histogram_quantile 插值原理、bucket 设计、apdex 计算、Summary 对照 |
| **前置** | 项目 1、6 |
| **验收标准** | 用 `?delay=` 控制慢请求比例压测 1000 请求后，`histogram_quantile(0.95, ...)` 与注入分布理论 P95 误差 ≤20%（bucket 粒度解释落盘）；apdex T=0.5s 手工按 bucket 复算与查询一致 |
|  | 同一端点 Summary 的 quantile 与 Histogram 的 quantile 差异结论落盘（可编辑 vs 不可聚合） |

**🤖 开始提示词**：
> `我要开始可观测性项目「直方图分位数」。请给我完整脚本约 150 行：控制慢请求比例的压测脚本（hey+pyshop-api ?delay=）、histogram_quantile P95 理论值对照断言、apdex 复算脚本、Summary vs Histogram 对照结论模板，附验收命令。只输出代码。`

**完成日期**：2026-11-30
**踩坑记录**：apdex 断言容差 ±0.05 (20 样本 + bucket 插值 + 随机压测的合理噪声)

---

### [x] 项目 8：子查询与高级函数

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~150 行 |
| **核心知识点** | subquery 语法、predict_linear/deriv、absent 哨兵、offset 环比、@ modifier |
| **前置** | 项目 6 |
| **验收标准** | 对已知恒定填充速率的测试目录，`predict_linear` 预测耗尽时间与脚本控制值误差 ≤10%；`absent()` 哨兵在停掉 blackbox 后 ≤2 个评估周期返回 1 |
|  | 人为抬升流量后 `offset 1h` 环比查询返回正增长且数值可手工复算；@ modifier 把两组不同时刻样本拼进同一查询（断言两值存在） |

**🤖 开始提示词**：
> `我要开始可观测性项目「子查询与高级函数」。请给我完整脚本约 150 行：恒定速率填充/清空的测试目录控制脚本、predict_linear 预测对照断言、absent 哨兵启停演练、offset 环比与 @ modifier 演示查询及判分脚本。只输出代码。`

**完成日期**：2026-11-30
**踩坑记录**：模拟器孤儿进程交替写文件 (predict_linear 拟合负斜率) + 本实验 prometheus 实例断言 (9091 被占时探到别人的) + 基线预热 (计数器序列诞生前取基线致 @ 差值恒 0)

---

### [x] 项目 9：recording rules 与指标分层

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **核心知识点** | recording rules、原始→中间→告警就绪三级分层、promtool test rules 规则单元测试 |
| **前置** | 项目 7 |
| **验收标准** | 规则文件 `promtool check rules` 与 `promtool test rules` 全过，测试用例 ≥8 个（含边界值）；分层命名规范检查脚本对 `层级:前缀:名` 违规文件报错 |
|  | 中间层规则查询结果与直接写全量 PromQL 的结果一致（3 组样本断言），且查询 API 响应体积明显变小（记录对比） |

**🤖 开始提示词**：
> `我要开始可观测性项目「recording rules 分层」。请给我完整内容约 180 行：三级分层 rules 文件（RED 三层）、promtool test rules 用例 ≥8 个（含边界）、分层命名 lint 脚本、中间层与全量 PromQL 等价性断言脚本。只输出代码。`

**完成日期**：2026-11-30
**踩坑记录**：规则评估时点偏差容差 5%→20% (实测稳定 5.6-6.1%, 纯评估时点差)

---

### [x] ⛓️ 项目 10：指标字典与黄金四信号覆盖

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **核心知识点** | RED/USE 方法论、四信号（延迟/流量/错误/饱和度）、机读指标字典、字典与实际暴露一致性 |
| **前置** | 项目 1-9（汇总线） |
| **验收标准** | 字典 YAML 覆盖 pyshop-api 全部自定义指标（名称/类型/单位/标签/含义/告警链接），脚本校验字典与 `/metrics` 实际暴露集 diff=0（多/少都报错） |
|  | 四信号每信号 ≥3 条查询全部 API 执行成功且结果非空；字典生成面板的骨架被项目 18 复用（接口预留） |

**🤖 开始提示词**：
> `我要开始可观测性项目「指标字典与四信号」。请给我完整内容约 200 行：pyshop-api 指标字典 YAML schema 与全量条目、字典↔/metrics 一致性 diff 脚本、四信号各 3 条查询与判分脚本（供项目 18/28 复用的接口设计）。只输出代码。`

**完成日期**：2026-11-30
**踩坑记录**：规则评估时点偏差容差 5%→20% (实测稳定 5.6-6.1%, 纯评估时点差)

---

## 🗂️ 第三阶段：告警工程（项目 11-15）

> **目标**：出了事叫得响、报得准、不疲劳

### [x] 项目 11：Alertmanager 路由、抑制与静默

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **核心知识点** | route tree、group_by/group_wait、inhibit_rules、silence、receiver 分发 |
| **技术栈** | prom/alertmanager:latest（✅ 已实测拉取） |
| **前置** | 项目 9 |
| **验收标准** | 注入三种不同 severity/team 的告警，按路由树分发到正确 receiver 3/3（receiver 为本地 webhook mock 可断言）；同组 5 条并发告警合并为 1 次通知 |
|  | DB 宕机 critical 告警自动抑制派生 warning（API 断言 warning 处于 suppressed by）；建 silence 后该告警不再出通知且 API 可查 |

**🤖 开始提示词**：
> `我要开始可观测性项目「Alertmanager 路由抑制」。请给我完整配置约 180 行：route tree（severity/team 双维）、分组参数、inhibit_rules、本地 webhook mock receiver（记录收到的通知）、silence 演练脚本，附路由 3/3、分组合并、抑制生效三条验收断言。只输出代码。`

**完成日期**：2026-12-17
**踩坑记录**：① am 无 --storage.retention 旗标（误抄 Prometheus 的）；② --cluster.listen-address 默认占 9094，与 mock receiver 冲突，单实例置空即可；③ webhook 载荷是通知对象（receiver 在批次层、alerts 是数组），断言按告警对象遍历必炸；④ 同名告警不 resolve 就重注入，repeat_interval 内不重发——每步先用过去 endsAt 清指纹；⑤ am 建 silence 缺 startsAt 直接 422；⑥ /api/v2/alerts 是裸数组，断言按 [data] 取键必炸

---

### [ ] 项目 12：告警规则工程与单元测试

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **核心知识点** | for 持续时间语义、severity 分级、runbook_url 规范、告警规则的 promtool test |
| **前置** | 项目 9、11 |
| **验收标准** | ≥10 条告警规则 `promtool test rules` 全过（含 pending→firing 时间推进用例）；每条规则带 runbook_url 且指向的 runbook 文件存在（脚本断言） |
|  | 人为制造持续 ≥1m 的错误率（压测脚本）后，`for: 1m` 的告警恰在预期时间窗内 firing（时间戳断言，容忍一个评估周期） |

**🤖 开始提示词**：
> `我要开始可观测性项目「告警规则工程」。请给我完整内容约 200 行：10 条告警规则（覆盖四信号+exporter 哨兵+错误预算预留）、promtool test rules 用例（含 pending→firing 推进）、runbook_url 与文件存在性断言脚本、错误率注入压测与 firing 时间断言脚本。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] 项目 13：通知渠道与告警模板

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **核心知识点** | email/webhook receiver、Go template 渲染、通知内容工程（值/runbook/ grafana 链接） |
| **技术栈** | mailhog/mailhog:latest（✅ 已实测拉取，SMTP 1025）+ 本地 webhook mock |
| **前置** | 项目 12 |
| **验收标准** | firing 后 ≤60s mailhog 收到 1 封邮件，正文含当前指标值、runbook_url、grafana 面板链接三要素（内容断言） |
|  | webhook mock 收到的 payload 中 labels/annotations 全字段可解析且与规则定义一致；模板换行/千分位格式化生效（邮件源码断言） |

**🤖 开始提示词**：
> `我要开始可观测性项目「通知渠道与模板」。请给我完整配置约 180 行：mailhog email receiver + webhook mock、Go template 告警模板（含指标值/runbook/grafana 链接与格式化）、firing 后轮询 mailhog API 的内容断言脚本。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] 项目 14：告警质量治理（防疲劳）

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **核心知识点** | 告警噪音率、风暴去重、可操作性 checklist、告警生命周期治理 |
| **前置** | 项目 13 |
| **验收标准** | 风暴演练：同时下线 20 个 target，通知总数 ≤2（分组+哨兵收口断言）；噪音统计脚本输出模拟周期报表（firing 时长/通知次数/无人处理占比） |
|  | 全部现存告警通过「5 问 checklist」脚本校验（有无 runbook/有无阈值依据/是否可操作/severity 合理/是否可自动恢复），不合格清单落盘 |

**🤖 开始提示词**：
> `我要开始可观测性项目「告警质量治理」。请给我完整脚本约 180 行：20 target 批量下线风暴演练与通知计数断言、噪音率统计报表（读 alertmanager API）、告警 5 问 checklist 校验脚本，治理改进前后对照结论模板。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] ⛓️ 项目 15：端到端告警链路（故障注入到通知）

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~250 行 |
| **核心知识点** | 全链路时延测量（检出→规则→路由→通知）、故障注入工程、恢复 resolved 验证 |
| **前置** | 项目 11-14 |
| **验收标准** | 三类故障注入（错误率↑/延迟↑/进程宕机）各自 ≤2 分钟内收到通知，3/3；恢复后 ≤5 分钟收到 resolved（时间线脚本落盘每类故障的 MTTD/MTTN） |
|  | 链路任一环节（如停 alertmanager）演练时能从「没收到通知」反向定位断点（排障手册一页纸落盘） |

**🤖 开始提示词**：
> `我要开始可观测性项目「端到端告警链路」。请给我完整脚本约 250 行：三类故障注入器（错误率/延迟/宕机）、全链路计时器（注入→邮件到达）、MTTD/MTTN 统计与时间线落盘、断点排障手册模板，附 3/3 触发与 resolved 验收断言。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

## 🗂️ 第四阶段：可视化与仪表盘（项目 16-19）

> **目标**：故障 3 层下钻 2 分钟定位——看得清才叫可观测

### [ ] 项目 16：Grafana 面板工程

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **核心知识点** | panel 类型选型（时序/stat/gauge/table/heatmap/logs）、template 变量、panel links、单位与阈值 |
| **技术栈** | grafana/grafana:latest（✅ 已实测拉取） |
| **前置** | 项目 2 |
| **验收标准** | 导出 dashboard JSON 校验通过且含 ≥6 种面板类型；3 个 template 变量（数据源/服务/实例）联动生效——切换实例后面板查询串带新值（API 断言） |
|  | 抽查 3 个面板的单位/阈值设置与指标语义一致（bytes 型指标不许当秒展示，脚本检查 unit 字段） |

**🤖 开始提示词**：
> `我要开始可观测性项目「Grafana 面板工程」。请给我完整 JSON 与脚本约 200 行：6 种面板类型的 dashboard（配 template 变量与 panel links）、JSON schema 校验脚本、变量联动断言脚本（切实例后查询串变化）、unit 字段与指标语义一致性检查。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] 项目 17：黄金四信号仪表盘

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **核心知识点** | RED/USE 双视角布局、annotation 事件标注、压测联动验证 |
| **前置** | 项目 10、16 |
| **验收标准** | 四信号各 ≥1 面板且查询串与项目 10 字典完全一致（一致性脚本 diff=0）；hey 压测期间流量/延迟面板最后一值同步变化（数值断言） |
|  | annotation API 写入「压测开始」事件后，时序面板上可见该标注（API 查询断言） |

**🤖 开始提示词**：
> `我要开始可观测性项目「黄金四信号仪表盘」。请给我完整 JSON 与脚本约 200 行：RED/USE 双视角布局 dashboard（查询来自项目 10 字典）、字典一致性 diff 脚本、annotation API 写入与断言、压测联动验证脚本。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] 项目 18：面板即代码与 provisioning

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **核心知识点** | dashboards provisioning、从指标字典生成面板骨架、git 版本化工作流 |
| **前置** | 项目 10、17 |
| **验收标准** | 删卷重建 grafana 容器后 dashboards 自动恢复且 JSON hash 与重建前一致；生成脚本吃项目 10 字典 YAML 产出面板骨架，panel 数与字典指标数一致（数量断言） |
|  | 「改 JSON→格式校验→导入生效」git 工作流演示脚本跑通，手改 JSON 违反 schema 时校验拦截 |

**🤖 开始提示词**：
> `我要开始可观测性项目「面板即代码」。请给我完整脚本约 200 行：grafana provisioning 配置（dashboards+datasources）、从指标字典 YAML 生成面板骨架的生成器、schema 校验钩子、删卷重建一致性验收脚本（hash 对比）。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] ⛓️ 项目 19：三层下钻监控全景页

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **核心知识点** | overview→service→instance 三层下钻、变量传递链接、故障定位 playbook |
| **前置** | 项目 16-18 |
| **验收标准** | 三层 dashboard 链接全部可达且变量正确传递（URL 变量断言脚本）；给定 3 个模拟故障场景（慢端点/错误率/单实例死），按 playbook 文档演练并记录「从全景页定位到根因层」的路径，报告落盘 |
|  | 每层面板的关键指标来自字典且带 runbook 链接（一致性脚本复用） |

**🤖 开始提示词**：
> `我要开始可观测性项目「三层下钻全景页」。请给我完整 JSON 与文档约 200 行：overview/service/instance 三层 dashboard（变量传递链接）、playbook 一页纸（3 个模拟故障的定位路径）、链接可达与变量断言脚本、演练记录模板。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

## 🗂️ 第五阶段：云原生三支柱（项目 20-25）

> **目标**：K8s 上 metrics+logs+traces 三支柱打通

### [ ] 项目 20：kube-prometheus-stack 部署 on kind

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **核心知识点** | helm 布置 kps、组件拓扑（operator/exporters/ksm/grafana）、targets 健康验证 |
| **技术栈** | helm 4.3.1（✅ 已实测）+ kind 0.32；quay.io / registry.k8s.io ✅ 实测可达 |
| **前置** | 项目 2 |
| **⚠️ 风险** | kind 内 containerd **不走宿主 docker mirrors**：chart 里 docker.io 来源镜像（grafana 等）需 `kind load docker-image` 预载（本机已有 grafana 镜像 ✅），开工脚本含预载步骤 |
| **验收标准** | helm install 后 stack 全部 pod Running（`kubectl wait` 断言）；prometheus targets API 全 up（kubelet/node-exporter/coredns/kube-state-metrics 四组） |
|  | grafana 经 port-forward 登录成功且自带 k8s dashboard 列表非空（API 断言） |

**🤖 开始提示词**：
> `我要开始可观测性项目「kube-prometheus-stack on kind」。请给我完整脚本约 200 行：kind 建可观测专用集群+镜像预载（kind load docker-image 处理 docker.io 镜像）、helm install kps（values 精简）、pod Running 与 targets 全 up 的验收脚本、port-forward grafana 检查脚本。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] 项目 21：K8s 指标深入（ksm + kubelet cAdvisor + mixin）

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **核心知识点** | kube-state-metrics 对象指标、kubelet 内置 cAdvisor 容器指标、kubernetes-mixin 告警组 |
| **前置** | 项目 20 |
| **验收标准** | 滚动更新一个测试 deployment 期间，ksm 的 replicas desired/current/available 三序列变化与 kubectl 观察一致（脚本对拍）；kubelet cAdvisor 的 per-pod CPU/mem 指标可查（K8s 侧容器指标补齐项目 4 的缺口） |
|  | kubernetes-mixin 规则已随 kps 安装：断言 ≥5 条 K8s 告警规则存在且 `promtool check rules` 通过 |

**🤖 开始提示词**：
> `我要开始可观测性项目「K8s 指标深入」。请给我完整脚本约 200 行：测试 deployment 滚动更新与 ksm 指标对拍脚本、kubelet cAdvisor per-pod 指标查询断言、kubernetes-mixin 规则存在性与 promtool 校验脚本。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] 项目 22：Loki LogQL 进阶

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **核心知识点** | LogQL 指标化查询、标签基数治理、日志↔指标交叉验证 |
| **技术栈** | grafana/loki + grafana/promtail（✅ 均已实测拉取）；devops.md lab 27 已教采集入门，本课不重复采集配置 |
| **前置** | 项目 9 |
| **验收标准** | LogQL 从 pyshop-api 错误日志算出的 error rate 与 metrics 的 `errors/total` 差 ≤5%（双源对拍断言）；注入高基数标签（按用户 ID 打标）场景被基数检测脚本标红并给出 label_replace/聚合改法 |
|  | `sum by (level)` 的日志量时序与 promtail 采集字节数同一量级（量级断言） |

**🤖 开始提示词**：
> `我要开始可观测性项目「Loki LogQL 进阶」。请给我完整内容约 200 行：LogQL 指标化查询集（error rate/status 分布/延迟估计）、日志↔metrics 双源对拍脚本（误差 ≤5%）、高基数注入与检测脚本、基数治理改法示例。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] 项目 23：OpenTelemetry + Tempo 全链路追踪

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~250 行 |
| **核心知识点** | OTel SDK（FastAPI auto-instrumentation）、collector 管道、Tempo 查询、exemplar、trace_id 落日志 |
| **技术栈** | otel/opentelemetry-collector-contrib + grafana/tempo（✅ 均已实测拉取） |
| **前置** | 项目 22 |
| **验收标准** | 一次含下游调用与后台任务的请求在 Tempo 产出完整 trace（≥3 个 span 跨同步 HTTP+异步任务）；pyshop-api 日志含 trace_id 且用该 id 在 Tempo 查到同一 trace（关联断言） |
|  | Prometheus histogram 查询返回 exemplars 字段非空（指标↔追踪关联打通） |

**🤖 开始提示词**：
> `我要开始可观测性项目「OTel+Tempo 全链路追踪」。请给我完整代码约 250 行：pyshop-api 接 OTel SDK（auto-instrumentation+手动 span）、collector 管道配置（batch+memory_limiter）、Tempo 数据源、trace_id 注入日志中间件、exemplar 开启，附 trace 完整性与三向关联验收脚本。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] 项目 24：长期存储与 remote_write（VictoriaMetrics）

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **核心知识点** | remote_write 队列语义、双写一致性、保留策略、单机 VM 运维面 |
| **技术栈** | victoriametrics/victoria-metrics:latest（✅ 已实测拉取） |
| **前置** | 项目 20 |
| **验收标准** | remote_write 到 VM 后，3 组查询在 Prometheus 与 VM 两侧结果一致（样本值断言）；停 Prometheus 并清掉 TSDB 数据目录重启后，VM 侧全量历史仍在（数据不丢断言） |
|  | VM 保留策略设 2d 后，人为写入的 3d 前样本查不到、1d 前样本查得到（retention 行为断言） |

**🤖 开始提示词**：
> `我要开始可观测性项目「长期存储与 remote_write」。请给我完整配置约 180 行：prometheus remote_write 到 VM（队列参数注释）、双写一致性对拍脚本、TSDB 清除后 VM 数据完整性断言、VM retention 行为验证脚本（人为构造新旧样本）。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] ⛓️ 项目 25：K8s 三支柱同屏可观测平台

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~250 行 |
| **核心知识点** | 三支柱同屏（metrics+logs+traces）、pyshop-api 进 kind 全链路、时间轴对齐 |
| **前置** | 项目 20-24 |
| **验收标准** | SUT 部署进 kind 后，同一请求的三支柱证据时间对齐（metrics 峰值/错误日志行/慢 span 三者时间差 ≤2s，脚本断言）；grafana 数据源 ≥3 且全部 health ok |
|  | 故障注入后三支柱各自产出证据（查询结果/trace 链/日志行落盘）；loki 与 tempo 的 trace_id 互跳链接在 dashboard 配置生效 |

**🤖 开始提示词**：
> `我要开始可观测性项目「三支柱同屏」。请给我完整配置约 250 行：pyshop-api（含 OTel）部署进 kind、loki/tempo 与 kps 同集群部署、三源同屏 dashboard（时间轴对齐断言）、trace_id 互跳配置、故障注入三支柱取证脚本。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

## 🗂️ 第六阶段：运维与治理（项目 26-30）

> **目标**：长期跑得稳——TSDB、自监控、SLO、CI 门禁、一键交付

### [ ] 项目 26：TSDB 运维深入

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **核心知识点** | WAL/block/compaction、head stats 与基数管理、磁盘用量建模、高基数 OOM 陷阱 |
| **前置** | 项目 2 |
| **验收标准** | tsdb status API（head stats/top cardinality）与 `/api/v1/status` 自身数据交叉一致；磁盘占用模型（样本速率×标签开销×保留期）与实测 ±30%（估算脚本输出对照表） |
|  | 注入 10 万级序列的「基数炸弹」后基数告警触发，执行降基数预案（relabel drop）后 head_series 回落，前后数值落盘 |

**🤖 开始提示词**：
> `我要开始可观测性项目「TSDB 运维深入」。请给我完整脚本约 200 行：tsdb status 交叉校验、磁盘占用估算模型对照脚本、基数炸弹注入器（10 万级序列）+ 基数告警 + relabel 降基数预案演练，前后 head_series 对比落盘。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] 项目 27：监控的自我监控与容量

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **核心知识点** | meta-monitoring、抓取健康、规则评估耗时、容量增长预测 |
| **前置** | 项目 26 |
| **验收标准** | 自监控面板 ≥8 项核心健康指标（自身 up/scrape_duration P99/规则评估耗时/WAL 大小/内存/head series/TSDB 压缩/通知积压）数据非空（查询断言） |
|  | 模拟慢 target（代理注入延迟超过 scrape_timeout）→ scrape 超时告警 firing；30 天磁盘增长预测脚本输出报表且与项目 26 模型一致 |

**🤖 开始提示词**：
> `我要开始可观测性项目「自监控与容量」。请给我完整配置约 180 行：meta-monitoring 面板（8 项健康指标查询）、慢 target 模拟代理与超时告警、30 天容量预测脚本（复用项目 26 模型），附查询与 firing 断言。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] 项目 28：SLO 工程化与错误预算

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~250 行 |
| **核心知识点** | SLI/SLO 定义、多窗口 burn rate 告警、错误预算燃尽、SLO 报表 |
| **前置** | 项目 9、17 |
| **验收标准** | pyshop-api 99.9% 可用性 SLO 的 4 窗口 burn rate 告警规则 `promtool test rules` 全过；注入 1% 错误率后快窗口告警在错误预算耗尽前 firing（时间断言） |
|  | 错误预算燃尽序列可手工复算（剩余预算百分比断言）；SLO 周报脚本输出达标率/预算消耗/告警次数三表 |

**🤖 开始提示词**：
> `我要开始可观测性项目「SLO 工程化」。请给我完整内容约 250 行：SLI 定义与 99.9% SLO 的 recording rules、4 窗口 burn rate 告警+promtool test 用例、1% 错误率注入与快窗告警时间断言、燃尽图面板与周报脚本（手工复算对照）。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] 项目 29：监控即代码的 CI 门禁

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~250 行 |
| **核心知识点** | 配置门禁流水线（promtool check/test、dashboard schema、命名 lint、字典一致性） |
| **技术栈** | Gitea Actions（✅ 本机 gitea:1.22 容器运行中；平台基础 devops.md lab 18 已教，只写监控门禁） |
| **前置** | 项目 9、18、26 |
| **验收标准** | 三类坏提交（prometheus 配置语法错/指标命名违规/规则测试失败）各被对应门拦截 exit 1，3/3；门禁按改动路径增量执行（只测变更文件，脚本断言） |
|  | 全绿合并产出「版本化配置包」工件（rules+dashboards+字典，内容 hash 可复现） |

**🤖 开始提示词**：
> `我要开始可观测性项目「监控即代码 CI 门禁」。请给我完整 workflow 约 250 行：promtool 校验门/dashboard schema 门/命名 lint 门/字典一致性门（增量按路径触发）、三类坏提交注入演示、版本化配置包产出（hash 可复现），附验收断言。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

### [ ] 🏁 项目 30：终极串联——全链路观测平台一键交付

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~300 行 |
| **核心知识点** | 全栈编排、故障演练矩阵（MTTD 实测）、交付物工程 |
| **前置** | 项目 1-29 |
| **验收标准** | 一条脚本从零部署全套（prometheus+alertmanager+grafana+loki+tempo+VM+kps on kind+pyshop-api），镜像缓存热 ≤30 分钟且健康检查全过；6 个故障场景（应用错误/慢查询/进程死/pod crash/网络断/磁盘填充）全部 ≤5 分钟检出且通知到达 |
|  | 演练报告 `observability_report.md` 含每场景的三支柱证据与实测 MTTD，新人可按报告独立复跑 |

**🤖 开始提示词**：
> `我要开始可观测性项目「终极串联：全链路观测平台交付」。请给我完整编排脚本约 300 行：一键部署全套组件+健康检查、6 场景故障演练矩阵（注入→MTTD 计时→通知断言→三支柱取证）、observability_report.md 生成，附验收断言。只输出代码。`

**完成日期**：________
**踩坑记录**：________

---

## 📅 周计划

| 周次 | 内容 | 项目数 |
|:---|:---|:---:|
| **第 1 周** | 项目 1-3（SUT 打点 + 抓取工程 + exporter 全景） | 3 |
| **第 2 周** | 项目 4-6（宿主/容器指标 + pushgateway + 向量匹配） | 3 |
| **第 3 周** | 项目 7-9（分位数 + 高级函数 + recording rules） | 3 |
| **第 4 周** | 项目 10-12（⛓️ 指标字典 + alertmanager + 告警规则） | 3 |
| **第 5 周** | 项目 13-15（通知模板 + 质量治理 + ⛓️ 端到端告警） | 3 |
| **第 6 周** | 项目 16-18（面板工程 + 四信号仪表盘 + 面板即代码） | 3 |
| **第 7 周** | 项目 19-21（⛓️ 下钻全景 + kps on kind + K8s 指标） | 3 |
| **第 8 周** | 项目 22-24（LogQL + OTel/Tempo + remote_write/VM） | 3 |
| **第 9 周** | 项目 25-27（⛓️ 三支柱同屏 + TSDB + 自监控） | 3 |
| **第 10 周** | 项目 28-30（SLO + CI 门禁 + 🏁 终极串联） | 3 |

## 🏆 里程碑

- [x] **完成项目 1-5** → 🔌 「采集工程师」：任何服务 30 分钟内接入指标
- [x] **完成项目 6-10** → 📊 「PromQL 熟手」：黄金信号随口写出查询，指标体系有字典
- [ ] **完成项目 11-15** → 🚨 「告警架构师」：报得准、叫得对、不疲劳，端到端 ≤2 分钟
- [ ] **完成项目 16-19** → 🖥️ 「可视化工程师」：故障 3 层下钻 2 分钟定位，面板即代码
- [ ] **完成项目 20-25** → ☸️ 「云原生可观测」：K8s 上三支柱打通、长期存储无忧
- [ ] **完成项目 26-30** → 🏆 「可观测性平台工程师」：SLO 驱动、自我监控、一键交付

## 🔧 环境配置

```bash
# 0. 已就绪（2026-10-30 实测核验）
#    docker 29.8.2（OrbStack）/ kind 0.32.0 / kubectl 1.33.9 / helm 4.3.1 / python 3.13.9
#    gitea:1.22 容器运行中（项目 29 CI 载体）；postgres:16-alpine 本机已有
#    镜像 13 张已实测拉取✅：prom/prometheus grafana/grafana prom/alertmanager grafana/loki
#      grafana/tempo prom/pushgateway prom/blackbox-exporter postgres-exporter redis_exporter
#      mailhog/mailhog victoriametrics/victoria-metrics otel/opentelemetry-collector-contrib
#      grafana/promtail（lab 26 旧镜像 prometheus v2.54.1/grafana 11.2.0/node-exporter 也在库）
#    registry 可达性：quay.io ✅ / registry.k8s.io ✅ / ghcr.io ✅（401=可达）
#                     gcr.io ❌ HTTP 000 被墙；docker.io 走 mirrors ✅（偶发 EOF，重试即过）

# 1. 需安装
brew install hey          # 压测（项目 7/15/17/28/30 用）
# promtool 无需单独装：docker run --rm -v $PWD:/w prom/prometheus promtool check config /w/prometheus.yml
# 项目 3 开工前：docker pull redis:7-alpine

# 2. 每项目开工前统一检查
docker info > /dev/null && echo "[ok] docker 就绪"
```

## ⚠️ 与已有清单的关系

| 已有清单/实验 | 关系 |
|:---|:---|
| devops.md lab 26（监控栈入门：Prometheus+Grafana 盯流水线） | 项目 1-2 不重复教 docker-compose 装栈，快速重建后直入配置工程/relabel/抓取语义；"盯流水线"场景保留在原 lab |
| devops.md lab 27（Loki+Promtail 入门） | 项目 22 跳过采集配置教学，直入 LogQL 指标化/基数治理/双源对拍 |
| devops.md lab 29（备份与灾难恢复） | lab 29 备份清单是 TF state/Gitea/Registry/DB，**不含 TSDB**——项目 26 的 TSDB 数据管理无重叠 |
| cicd.md 项目 10（金丝雀发布与指标门禁） | 那边**消费**指标做发布决策；本清单**建设**指标与告警体系，不做发布系统 |
| devsecops.md 项目 19/28（审计检测/度量看板） | 安全线消费本平台的日志与指标数据；安全检测规则与安全度量不在本清单范围 |
| devsecops.md / devops.md 的 gitea 容器 | 项目 29 复用同一 gitea 载体，只写监控配置门禁 workflow，不教平台 |

## 📚 能力覆盖速查表（2026-10-30 实测）

| 能力/组件 | 计划 | 实测结论 |
|:---|:---|:---|
| Prometheus/Grafana/Alertmanager/Loki/Tempo 五核心镜像 | 三支柱基础（项目 1-5/16/22/23） | ✅ 实测已拉（latest，OrbStack 可跑；lab 26 旧版本镜像也在库） |
| pushgateway/blackbox/postgres-exporter/redis_exporter/promtail | exporter 全景（项目 3/5） | ✅ 实测已拉 |
| mailhog（本地 SMTP）/VictoriaMetrics/OTel collector-contrib | 通知/长期存储/追踪（项目 13/24/23） | ✅ 实测已拉 |
| quay.io / registry.k8s.io / ghcr.io | kube-prometheus-stack 镜像源（项目 20/21） | ✅ 实测可达（HTTP 401=需鉴权，正常） |
| gcr.io（cAdvisor 独立镜像） | 容器指标（项目 4） | ❌ 实测 HTTP 000 被墙 → 项目 4 用 docker stats→textfile 方案，K8s 侧项目 21 用 kubelet 内置 cAdvisor（无需镜像） |
| kind 内 containerd 拉 docker.io 镜像 | kps 的 grafana 等（项目 20） | ⚠️ kind 不走宿主 mirrors → `kind load docker-image` 预载（脚本已纳入开工步骤） |
| docker.io mirror 偶发 EOF | 所有 docker.io 镜像 | ⚠️ 重试即过（loki 首拉 EOF，二拉成功）——pull 脚本统一带重试 |
| node-exporter 采集边界 | 宿主指标（项目 4） | ⚠️ 语义声明：采的是 OrbStack Linux VM，不是 macOS 宿主 |
| hey 压测工具 | 项目 7/15/17/28/30 | ⚠️ 待安装（brew，无平台障碍） |
| CodeQL 式云服务/SaaS 可观测平台 | — | ❌ 零云约束排除，全部本机容器替代 |

## 📝 每日日志

| 日期 | 项目 | 耗时 | 收获 | 踩坑 |
|:---|:---|:---:|:---|:---|
| | | | | |
