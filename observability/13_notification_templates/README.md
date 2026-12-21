# 13 · 通知渠道与模板：告警如何变成一封可读的邮件

## Background

Alertmanager 决定"发给谁、发几条"（lab 11），但告警最终以什么形态到达值班人手里，取决于通知渠道与模板。默认模板的问题：主题只有 `[FIRING] <count>`，正文是一坨无结构的标签列表——值班人从邮件里读不出"哪个实例、什么问题、该看哪篇文档"。

自定义模板用 Go template 把告警的结构化数据（labels / annotations / 分组）渲染成主题与正文：主题带状态与告警名，正文逐条列出实例与摘要，注解里的 runbook_url 直达处置文档。SMTP 渠道对接一个本地 mailpit（mailhog 的继任者）做收件断言。

## What

最小栈：alertmanager（9093）+ mailpit（1025 SMTP / 8025 Web&API）。告警仍走 API 注入（不依赖 Prometheus），邮件落在 mailpit 里供 API 断言。

邮件三要素与它们的配置来源：

| 要素 | 配置位置 | 教学断言 |
|---|---|---|
| To（路由目标） | `email_configs.to` | 1 封邮件，收件人 oncall@pyshop.dev |
| Subject（主题） | `headers.Subject` + `custom.subject` 模板 | `[firing] SubjectDemo ×1`；3 条合并后 `×3` |
| Body（正文） | `html` + `custom.body` 模板 | `{{ .Labels.instance }}`/`{{ .Annotations.summary }}`/runbook_url 全部展开 |

四个阶段断言：收件人路由+主题模板 → 正文变量逐项展开 → 分组合并（3 条告警 1 封邮件 ×3，正文逐条列出）→ 恢复邮件（`send_resolved: true` 时收到 `[resolved]` 主题）。

## When to Use

典型场景：告警通知按团队定制主题/正文；把 runbook 链接塞进每条通知；验证分级告警在通知里的可读性。

何时不用：通知走 IM/webhook（模板语法相同但渠道不同，本实验的 mailpit 断言不适用——lab 11 的 webhook mock 是那种场景）；只需要确认"告警有没有发"而不关心内容（lab 11 已覆盖）。

同类方案对比：webhook → IM 机器人（企业微信/钉钉/Slack）是最常见生产形态，email_configs 的模板变量（`.Alerts`/`.GroupLabels`/`.CommonAnnotations`）完全一致，换个 receiver 而已。

## Quick Start

```bash
./notify_templates.sh all          # 全流程: up → subject → body → group → resolved → clean
./notify_templates.sh subject      # 只跑主题模板断言
```

成功判据：四段断言全 ok——1 封邮件落 To 正确、主题按模板渲染、正文变量逐项展开、恢复邮件带 `[resolved]` 主题。

诚实预期：mailhog 原计划因镜像不可达换用 mailpit（mailhog 已停止维护、无官方 arm64 镜像、Docker Hub 直连超时 + daocloud 白名单拒绝）。mailpit 的 Web API 与 mailhog v2 形状差异极大（实测）：列表不含正文、`Subject` 是顶层字符串、`To` 是 `{Name,Address}` 对象数组、详情无 `Headers`/`Content` 字段（正文在顶层 `Text`/`HTML`）——脚本的 `mh_fetch` 按实测形状归一成统一的 `{to, subject, body}`。

## How It Works

`alertmanager.yml` 的 `templates:` 挂载 `custom.tmpl`，receiver 的 `headers.Subject` 与 `html` 分别引用 `custom.subject` / `custom.body` 两个 `define`。模板上下文：`.Status` 是小写的 firing/resolved，`.Alerts` 是本组全部告警（`range` 展开），`.GroupLabels` 是分组键，`.CommonLabels`/`.CommonAnnotations` 是全组一致的公共标签/注解——不一致的注解不会出现在 Common 里。

投递时序由分组定时器驱动：`group_wait 1s` 内到达的告警合并进同一封（主题 `×N` 计数）；告警 resolve 后，下一个 `group_interval` tick 投递恢复邮件（状态跃迁触发的通知不受 repeat_interval 限制，repeat 只管"不变的 firing 重发"）。

## Pitfalls & Q&A

### Q1：邮件永远发不出来，Alertmanager 日志报 dial tcp EOF？

`smtp_require_tls` 默认 true——AM 会尝试 STARTTLS 升级，mailpit/mailhog 这类本地 sink 不支持，握手直接失败。教学/本地环境必须显式 `smtp_require_tls: false`。生产对接真实 SMTP 时通常要打开并配认证。

### Q2：告警恢复了却收不到恢复邮件？

`send_resolved` 默认 **false**——email/webhook 渠道不显式开启就只发 firing、吞掉 resolved。这对"恢复通知"是静默陷阱：事故结束了但没人知道。

### Q3：重跑同一告警名，邮件不来了？

`repeat_interval` 的分组记忆：同名告警已在某分组发过通知，1h（教学配置）内同指纹重发不投递——lab 11 Q1 的同一机制在邮件侧的表现。所以本脚本每步用**全新 alertname**（SubjectDemo/BodyDemo/GroupDemo/ResolveDemo），对照组永远干净。

### Q4：`.CommonAnnotations` 里少了 runbook_url？

Common 前缀意味着"全组一致"：只有组内每条告警的注解都相同才会进 `.CommonAnnotations`。注入告警时漏写某条的 runbook_url，正文模板就渲染为空。逐条模板变量（`range .Alerts` 里的 `.Annotations.summary`）不受此影响。

### Q5：AM 刚重启完就注入告警，firing 邮件永远不来？

实测复现：AM 启动后 ~1s 内注入的告警，API 已能接收（`/api/v2/alerts` 可见、路由已分配 receiver），但 firing flush 会丢——该分组直到状态跃迁（60s 后自解析）才补偿发一封 `[resolved]`，firing 邮件永远不来。脚本的 `do_up` 在就绪后强制 `sleep 10` settle 期。教训：**"API 能收"≠"调度器管线就绪"**，重启 AM 后注入前要留缓冲。

### Q6：告警 60 秒后自己变 resolved？

API 注入不带 `endsAt` 时，Alertmanager 用 `global.resolve_timeout`（本配置 1m）作为默认过期——注入 60s 后告警自解析、发恢复邮件，后续断言全被污染。`notify` 显式带 `endsAt=now+1h`；要测 resolved 就用过去时间戳的 endsAt 主动触发（脚本的 `resolve` 函数）。
