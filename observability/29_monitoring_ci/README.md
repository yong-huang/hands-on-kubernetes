# 29 · 监控即代码 CI 门禁：四类门禁 + 增量执行 + 配置包指纹

## Background

前面 17 个实验沉淀的治理规则（promtool 单测、字典 diff、告警三件套约定）散落在各自脚本里——没有人会在合并前手动全跑一遍。本实验把它们收编成一个 CI 入口校验器：**四类门禁、增量执行、exit code 说话**。合并请求里改了监控配置？门禁自动只跑受影响的实验目录；任何一类失败即阻断。配置包指纹让"交付的是哪一版监控"可追溯。

## What

`monitoring_gate.sh`（prom/prometheus 镜像内跑 promtool，宿主零依赖）：

| 门禁 | 内容 | 失败形态 |
|---|---|---|
| 语法 | `promtool check rules/config`（prometheus.yml 的 rule_files 路径改写到挂载位）+ AM 配置 YAML 级校验 | 配置无法被加载 |
| 单元 | 目录内有 `*_test.yml` 即 `promtool test rules` | 场景断言失败（12/28 的全部时间推进断言都受它保护） |
| 词典 | dashboard expr 提取指标 ⊆ `metric_dictionary.yml` | diff ≠ 0（lab 17 的治理口径全局化） |
| 约定 | 告警必须带 `for` + `labels.severity` + `annotations.runbook_url` | 缺任一即打回（5 问第 2 条的机器化） |

三种运行模式：`all`（全量）/ `changed`（git 变更涉及的实验目录，增量）/ `pack`（全部配置按路径排序拼接 sha256 前 16 位，落盘 `data/monitoring_package.sha256`）。

实测：全量门禁 53 项断言全绿（exit 0）；注入一条缺 runbook 的规则 → 约定门禁精确点名 → exit 1 阻断。

## When to Use

典型场景：CI pipeline 的监控配置 stage（`monitoring_gate.sh changed` 秒级增量）；配置包发布审计（指纹随版本走）；新人提交第一份告警规则（约定门禁代替口头规范）。

何时不用：配置还在草稿期（门禁只对"要合并的"配置讲道理）；一次性实验配置（各实验自己的 e2e 脚本已覆盖）。

同类方案对比：promtool 的 GitHub Action（只做语法+单测两类）；本实验把词典/约定两类治理门禁并进去，一个入口管全部口径。

## Quick Start

```bash
./monitoring_gate.sh all      # 全量 53 项
./monitoring_gate.sh changed  # CI 增量
./monitoring_gate.sh pack     # 配置包指纹
```

成功判据：all 模式门禁全绿 exit 0；向任一实验注入缺 runbook 的规则后重跑 → exit 1 且 FAIL 行精确到文件与告警名。

诚实预期：AM 配置的门禁是 YAML 级（prom/prometheus 镜像无 amtool）——route/receivers 存在性与根 receiver 指向；AM 语义级校验需要另装 amtool。

## How It Works

增量机制：`git diff --name-only HEAD` 提取 observability 下变更路径 → 按实验目录去重 → 四类门禁只跑这些目录。目录内又是文件级定位（改了 rules 只跑语法+单元+约定；改了 dashboard 只跑词典）。全量模式约 53 项、增量通常个位数——CI 时间可控。

promtool 在容器里跑的关键是**路径语义**：`check config` 会真的去打开 `rule_files`——教学配置里的 `/etc/prometheus/rules/...` 容器内路径在宿主不存在，门禁先 sed 改写到本次挂载位再校验；`test rules` 的 `rule_files` 相对路径按 **promtool 的工作目录**解析，挂载点 `-w` 必须切到测试文件所在目录。

## Pitfalls & Q&A

### Q1：09 实验全目录被误判为"rules"？

case 模式 `*rules/*` 会匹配 **实验目录名**——`09_recording_rules/configs/prometheus/prometheus.yml` 含子串 `rules/`，被第一个模式截胡进了 rules 分支，用 `check rules` 校验 prometheus 配置当然失败。修法：模式锚定 `*/configs/rules/*`。教训：路径分类的模式要锚定分隔段，别让目录名漏进来。

### Q2：门禁说单元测试失败，单跑却 SUCCESS？

时序陷阱：先跑过一次单测（当时 exp_annotations 还没写 runbook_url），随后给规则文件补了 `annotations.runbook_url` ——测试文件里的 `exp_annotations` 是**全量匹配**（缺一个键就 fail），规则侧的任何注解新增都会让旧测试文件过期。修法是同步补齐测试的 exp_annotations，且今后规则注解变更与测试文件同一 PR。

### Q3：promtool check config 报 rule_files 不存在？

`check config` 不是纯语法检查——它会打开 `rule_files` 引用的每个文件。教学配置里的 `/etc/prometheus/rules/...` 是**容器内路径**，宿主运行时必须先改写（本门禁 sed 到挂载位）。同理 `test rules` 的相对路径按 promtool 的 CWD 解析——`-w` 切到测试文件目录。

### Q4：注入坏规则验证门禁时，FAIL 数比预期多？

约定门禁按"文件里每条 alert"报告，注入 1 条违规 → 1 条 FAIL 是预期；但如果同时改了别的实验配置（git 工作区是共享的），changed/all 模式会连带报出——门禁看到的永远是当前工作区全貌，不是你脑子里想查的那一个文件。
