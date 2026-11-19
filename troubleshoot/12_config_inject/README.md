# 12 · 配置注入三坑：无事件的静默故障

> 最难排的故障是没有报错的故障：ConfigMap 的 key 拼错、Secret 双重编码、env 与挂载文件同名打架——三种注入全部"合法但错"，events 干净、Pod 健康、日志正常，只有程序行为诡异。本项目演练"比对法"排障：声明（YAML）与实际（容器内）逐项对照。读完本篇，你将掌握这类静默故障的唯一系统打法，以及 env 与 volume 的优先级语义。

## Background

静默故障的处理现场常见两种徒劳：反复重启（配置还是那份配置，重启一万次行为不变）、盯着 events 等线索（永远不会来——Pod 没有崩溃，控制器没有理由发事件）。没有报错不代表没有病，只代表病在"声明与实际不符"这一层，报错机器看不见。

比对法是这类故障的唯一系统打法：把"我以为配置是什么"（YAML 声明）与"配置实际是什么"（容器内实测）逐项对照，差异即病因。本项目造三种"合法但错"，每一种都逼你走一遍比对。

## What

配置注入有三条通路：env 变量（env/envFrom）、volume 挂载（ConfigMap/Secret 挂成文件）、以及两者同名的混合。三条通路各有静默坑：key 拼错让挂载目录里根本没有期望的文件；base64 双重编码让解码出来的是乱码；env 与挂载文件同名时 env 优先级覆盖文件。

一句话心智模型：**这三种病都是"许愿与收货不符"——许愿单（YAML）看着没问题，收到的货（容器内实际）不是许的那件**。比对法就是拿着许愿单验收收货。

但和网购不同的是，这里没有退货通道：ConfigMap 的 key 拼错时，挂载目录里是**没有文件**而不是装错内容的文件——要靠"期望文件名不在目录里"这种存在性判断来发现。

三型指纹（真机实录，全部零事件零崩溃）：

| 型 | 注入 | 声明侧 | 实际侧（比对发现的差异） |
|:---|:---|:---|:---|
| ① MISSKEY | ConfigMap key 拼错（API_MODE→API_MOOD） | 挂载 /etc/app 期望 API_MODE | 目录里只有 API_MOOD——期望文件不存在 |
| ② BADB64 | Secret 值双重 base64 | API_TOKEN 解码后应为 supersecret | 解一次出来仍是乱码 |
| ③ OVERRIDE | env=fast 与挂载文件 slow 同名 | 两处声明都"生效" | env 优先级覆盖文件，程序读到 fast |

## When to Use

典型场景：改了 ConfigMap 后程序行为没变化（key 错或没触发热加载）；接 Secret 后鉴权全挂（双重编码或 key 不对）；配置项有两处来源且互相矛盾（③ 的语义打架）。

何时不用：Pod 在 CrashLoop（先做项目 02 分诊——那是崩溃不是静默）；读配置报错但 Pod 未重启（可能是热加载类 bug，属应用层）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 反复重启 | 配置不变行为不变 | 从不 |
| 声明 vs 实际比对（本项目） | 静默故障唯一系统打法 | events 干净时一律先走这条 |
| kubectl diff | 对照期望与集群现状 | 有 GitOps 底座时的补充 |

## Quick Start

前置条件：

- kubectl context 指向 k8s-learn，victim 靶场健康（inject 会强制门禁）
- 无镜像构建需求（三种注入全部是 kubectl patch/apply 字段级操作）

① MISSKEY 全程实录（key 拼错，挂载目录缺文件）：

```bash
cd troubleshoot/12_config_inject
./config.sh inject MISSKEY
./config.sh state             # 第一现场: 声明侧清单 + env 实况
```

真实输出（注入横幅）：

```text
声明: 挂载 /etc/app 期望读到 API_MODE。实际: 目录里只有 API_MOOD(key 拼错)
```

比对的第一个关键点：**victim-api 是 scratch 无 shell 容器**——`kubectl exec sh` 这条路在真实生产镜像上往往不存在，声明侧比对（`get cm` 的 keys、deploy 的 env/volumeMounts 清单）是唯一路径。

②③ 同一流程（`inject BADB64|OVERRIDE` → `state`），指纹见表格；卡住看 `hint`。`clean` 一键还原（删 cm/secret + 回写 manifest）。

## How It Works

### 分诊决策树：静默故障的三条比对路径

```text
行为诡异 + events 干净 + Pod 健康
│
├─ 程序读的是 env 变量?
│   ├─ env 来自 secretRef .................... ② 解码验证: base64 -d 后是乱码即双重编码
│   └─ env 显式 value ........................ ③ 对照挂载文件的同名项(谁覆盖谁)
└─ 程序读的是挂载文件?
    └─ ① 对照挂载目录的文件名列表与期望 key: 期望文件不在 = key 拼错
```

### 三型指纹与修复对照表

| 指纹（比对发现） | 病因 | 修复 |
|:---|:---|:---|
| 期望文件名不在挂载目录里 | ① ConfigMap key 拼错 | 改 ConfigMap 的 key（挂载目录随 key 重命名自动更新） |
| base64 -d 一次出来仍是乱码 | ② Secret data 双重编码 | 用 stringData 重写（K8s 代你编码一次） |
| env 与挂载文件同名不同值 | ③ env 优先级覆盖文件 | 删 env 或改文件，两处声明合一 |

### env 与 volume 同名时的优先级语义

容器启动时 env 变量已由 API 侧注入完毕；volume 挂载是 kubelet 后续动作。程序读 env 就读到 env 的值——**env 显式声明的优先级高于挂载文件的同名项**（这不是 K8s 强制的"覆盖"，而是程序读取顺序的必然结果：大多数框架 env > file）。

修复方向是消灭"两处声明"：同一配置项只留一个来源。

### YAML 关键字段为什么这么写

```yaml
# ② 的正确写法: stringData 免手工 base64（写明文, K8s 代编码一次）
stringData:
  API_TOKEN: supersecret
# ② 的错误来源: data 里塞了"已编码过一次的字符串再编码一次"的产物
data:
  API_TOKEN: c3VwZXJzZWNyZXQ=   # 这是正确的一次编码; 双重编码解出来是 YzN1... 之类乱码
```

## Pitfalls & Q&A

- **scratch 容器没有 exec**：`kubectl exec sh` 在 distroless/scratch 镜像上必死（labs/26 的 kubectl debug 是进阶工具）——比对法要落到"声明侧"工具链（get cm/secret/deploy -o jsonpath）
- **JSON patch 的 null 数组**：对从不存在的数组字段做 `add /-` 会被 422（null 不能 append）——整路径 add 数组值；本项目三个 patch 都因此改写过
- **volumeMounts 与 volumes 必须同一原子 patch**：分开提交时第一个请求里的 mount 引用悬空 volume，API 直接拒绝——报错原文 `volumeMounts[0].name: Not found: "cfg"`
- **ConfigMap 热加载有延迟**：挂载更新由 kubelet 同步（最长约 1 分钟），改完配置别急着断言"没生效"

Q1：为什么这类故障 events 里什么都没有？

events 记录的是"控制器做了什么"（调度、拉镜像、探针失败），而三种注入的配置都完全合法——kubelet 正常挂载、进程正常启动，没有任何环节失败，自然无事件。**合法但错**是这一族故障的本质，比对法因此而生。

Q2：怎么避免双重编码这种低级错误？

写 Secret 一律用 stringData（明文），不用手工 base64 的 data 字段；CI 里加 lint（data 值解码后应可读）。K8s 把 stringData 设计出来就是为了消灭手工编码这个错误源。

Q3：③ 里程序到底读到 fast 还是 slow？

取决于程序读哪条通路：读 env 得 fast（env 注入完成于容器启动前），读文件得 slow。同一个配置名两处声明 = 行为随程序实现而变——这就是"语义打架"必须消灭的原因：不消灭，故障现象就不确定。

Q4：改了 ConfigMap 之后挂载文件会自动更新吗？

会（kubelet 同步，最长约 1 分钟），且对 env **无效**——env 是启动时注入的快照，改 ConfigMap 后 env 型引用的 Pod 必须重启才能拿到新值。这也是"改了配置没变化"的高频原因之一：env 型配置改了 CM 不重启等于没改。
