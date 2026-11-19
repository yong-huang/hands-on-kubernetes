# 03 · ImagePullBackOff 家族：拉不下来的三种病

> Pod 卡在 ImagePullBackOff/ErrImagePull 时，镜像根本没到节点——与 CrashLoopBackOff（容器反复死）是发生在不同层面的两类病。
>
> 本项目在一次性 chaos-pull 集群上注入三类真实拉取故障（tag 不存在、私有源未授权、http 源未声明）。
>
> 练习从 kubelet 转抄的 registry 原文里读出病因，并走通三条真实修复路径（改对名字、配 imagePullSecrets——把私有源凭证挂到 Pod 上的机制、声明 certs.d 源——containerd 的节点级配置目录，按源声明访问方式）。读完本篇，你将能把"拉不下来"从一句抱怨变成一个可路由的诊断。

## Background

国内集群里"拉不下来"是最日常的故障，但团队处理它的方式往往最粗糙：看到 BackOff 就删 Pod、换源、加代理三板斧齐上，能拉下来就收工。拉下来 ≠ 修对了——三类病因（名字错、没凭证、协议错）修法完全不同，瞎试会掩盖真实的配置缺陷，下次换个环境照样犯。

kubelet 其实把答案写在 Events 里了：pull 失败时它会**原文转抄 registry 的应答**（401、not found、协议错各不相同）。缺的是一套把应答文本对号入座的指纹表，这正是本项目要练的。

## What

镜像拉取发生在 kubelet 调用容器运行时（containerd，节点上负责真正拉镜像起容器的组件）向 registry 发请求的链路上。

任何一环不合格——名字不存在、凭证缺失、协议错配——kubelet 都会把 registry 的原始应答抄进 Events，然后按指数退避反复重试，Pod 永远到不了"容器启动"那一步。

一句话心智模型：**ImagePullBackOff 是采购单被退回，CrashLoopBackOff 是货物到手后用坏了**——前者死在收货前（节点上根本没有这个镜像），后者死在使用中。两者最大的可观测差异：pull 类故障的 restartCount 恒为 0、lastState 为空（容器从未启动过）。

三型指纹（本项目的注入均落在 chaos-pull 集群，共享集群 k8s-learn 不参与）：

| 型 | 注入镜像 | registry 应答原文（Events 摘录） |
|:---|:---|:---|
| ① MISS tag 不存在 | `anonreg:5000/private/victim-web:nope` | `...victim-web:nope: not found` |
| ② AUTH 无凭证 | `authreg:5000/private/victim-web:lab` | `pull access denied, repository does not exist or may require authorization: authorization failed: no basic auth credentials` |
| ③ PROTO 源未声明 | `anonreg2:5000/private/victim-web:lab` | `Head "https://anonreg2:5000/...": http: server gave HTTP response to HTTPS client` |

## When to Use

典型场景：私有化环境换镜像源后 Pod 集体拉不动（多半是 ③ 源未声明）；接了 Harbor/Nexus 私仓忘了配凭证（②）；CI 推完镜像 Pod 拉的还是旧清单里的 tag（①）。

何时不用：Pod 已经反复重启且 restartCount 在涨（那是 CrashLoop，先做项目 2 的分诊）；镜像在节点上存在但启动失败（容器问题，不是拉取问题）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 换源三板斧（删 Pod/换源/加代理） | 碰运气，掩盖病因 | 从不 |
| 指纹分诊（本项目） | 读 registry 原文 → 定点修 | 拉取类故障一律先走这条 |
| 预载镜像（kind load） | 绕过 pull 链路 | 演示环境，且要意识到它让 pull 故障隐身 |

## Quick Start

前置条件：

- kind v0.32+、docker；`registry:2` 镜像经国内源可得（本机已实测 daocloud 源可用）
- 本机已有 victim-web:lab 镜像（`../01_victim_target/victim.sh` 产出；ensure 的 push 步骤要用它）
- htpasswd 命令（生成 registry 认证文件；macOS 自带，Linux 装 apache2-utils）
- k8s-learn（本系列的共享练习集群）全程不参与。chaos-pull 集群由脚本创建（certs.d——containerd 在节点上的配置目录，每个 registry 一个子目录声明该源走 http 还是 https——预配了 anonreg/authreg 两个 http 源声明；anonreg2 故意不声明，留给 ③）

```bash
cd troubleshoot/03_imagepull_family
./imagepull.sh ensure              # 建集群 + 起 registry + 推镜像（约 2 分钟）
./imagepull.sh inject MISS         # 注入 ①：tag 不存在
./imagepull.sh logs                # 第一现场
```

① 的真实输出（registry 原文：not found——源应答了，但没这个 tag）：

```text
Warning  Failed  2s  kubelet  Failed to pull image "anonreg:5000/private/victim-web:nope": rpc error: code = NotFound desc = failed to pull and unpack image "anonreg:5000/private/victim-web:nope": failed to resolve reference "anonreg:5000/private/victim-web:nope": anonreg:5000/private/victim-web:nope: not found
```

② ③ 同一流程（`./imagepull.sh inject AUTH|PROTO` → `logs`，卡住看 `./imagepull.sh hint`），三段原文见表格。完整修复实录——② 未授权走生产级修复（imagePullSecrets 凭证）：

```bash
kubectl delete pod pull-test --force --grace-period=0
kubectl create secret docker-registry authcred \
  --docker-server=authreg:5000 --docker-username=admin --docker-password=labpass
kubectl run pull-test --image=authreg:5000/private/victim-web:lab --restart=Never \
  --overrides='{"spec":{"containers":[{"name":"pull-test","image":"authreg:5000/private/victim-web:lab","imagePullPolicy":"Always"}],"imagePullSecrets":[{"name":"authcred"}]}}'
kubectl wait --for=condition=Ready pod/pull-test --timeout=60s
kubectl get pod pull-test
```

真实输出：

```text
pod/pull-test condition met
NAME         READY   STATUS    RESTARTS   AGE
pull-test    1/1     Running   0          1s
```
——配好凭证后同一个源、同一个镜像，拉取成功。

① 的修复是改对 tag：先 `kubectl delete pod pull-test --force --grace-period=0`，再重跑 `kubectl run` 用 `:lab`（与 ② 同款，只是镜像名换成 anonreg:5000/private/victim-web:lab、无需 Secret）。

③ 的修复是给节点声明 http 源，三步（chaos 集群里放心练）：

```bash
# 1. 宿主机写声明（ensure 故意不建 anonreg2 目录——③ 测的就是未声明的源）
mkdir -p .certs.d/anonreg2:5000
cat > .certs.d/anonreg2:5000/hosts.toml <<'EOF'
server = "http://anonreg2:5000"
[host."http://anonreg2:5000"]
  capabilities = ["pull", "resolve"]
EOF
# 2. 节点容器内重启运行时（macOS 没有 systemctl，所以要 exec 进节点）
docker exec chaos-pull-control-plane systemctl restart containerd
# 3. 重建 Pod（必须重建：退避中的旧 Pod 不会走新配置；复用 ② 的 kubectl run——镜像换 anonreg2:5000/private/victim-web:lab、去掉 imagePullSecrets、保留 imagePullPolicy: Always），再 ./imagepull.sh verify
```

改完 `./imagepull.sh verify` 验收，`clean` 拆场。

## How It Works

### 分流决策树（只读 Events 一处现场）

```text
ImagePullBackOff / ErrImagePull（restartCount 恒为 0）
│
└─ 读 Events 里 registry 的应答原文
    ├─ not found / manifest unknown .............. ① 名字错：tag 还是 repo？
    │     用 docker manifest inspect 对照正确名字，定位是 tag 还是 repo 写错
    ├─ unauthorized / no basic auth credentials ... ② 凭证缺失：修 imagePullSecrets
    └─ server gave HTTP response to HTTPS client .. ③ 协议错配：节点没声明 http 源
          修 certs.d/hosts.toml + 重启 containerd
```

### 三型指纹与修复对照表

| 指纹原文（Events 摘录） | 病因层 | 修复 | 修复后的样子 |
|:---|:---|:---|:---|
| `...: not found` | 名字不存在 | 改对 image 的 tag/repo | 同源同名 `:lab` Ready |
| `authorization failed: no basic auth credentials` | 私有源无凭证 | docker-registry Secret + imagePullSecrets | 带凭证 Ready |
| `server gave HTTP response to HTTPS client` | 节点未声明 http 源 | certs.d/hosts.toml 声明 + 重启 containerd | 声明后 Ready |

排查路径三步：先看 restartCount（0 = pull 类，转本表；增长 = CrashLoop，回项目 2）；再读 Events 的 registry 原文对号入座。

最后按表修复，用 Pod Ready 验收。

### 为什么 pull 故障永远不会变成 CrashLoop

pull 发生在容器创建**之前**：registry 404/401 时 containerd 拿不到镜像层，容器进程从未存在，没有"死"可言——restartCount 恒 0、lastState 恒空。

CrashLoop 的前提是容器至少启动过一次。这也是 `--previous` 在 pull 类故障里永远为空的原因：没有上一世。

### 节点侧 vs Pod 侧：两种凭证的分工

② 的修复有两层：Pod 侧 imagePullSecrets（本项目演示，作用于单个 Pod）与节点侧 containerd 凭证配置（作用于整节点，通常由私有化发行版预置）。

分不清"该配哪一侧"时，看拉取方：每个 Pod 各自拉私有镜像用 Pod 侧；节点统一镜像源用节点侧。

## Pitfalls & Q&A

- **IfNotPresent 让 pull 故障隐身**：注入/复现时若镜像恰好在节点缓存里，pull 根本不会发生（本项目测试 Pod 一律 `imagePullPolicy: Always`，就是这个原因）
- **报错文本自带歧义**：`pull access denied, repository does not exist or may require authorization` 把"不存在"和"未授权"混在一句话里（registry 故意不泄露仓库存在性）；消歧靠结尾短句——`no basic auth credentials` 才指向凭证。registry 的 HTTP 层原文是 `unauthorized: authentication required`，kubelet 抄进 Events 时会再包一层
- **fix 完不删 Pod**：改了 Secret 或 certs.d 后，旧 Pod 的重试仍在退避里，必须重建 Pod 才会走新配置
- **registry 容器要挂对网络**：kind 所有集群共享 `kind` docker 网络，registry 挂别的网络节点根本解析不到（本项目脚本动态探测节点所在网络）

Q1：为什么本项目要动节点（certs.d + 重启 containerd）而不是全在 k8s-learn 上做？
③ 型的修复本质是节点配置。线约定组件级/侵入式操作不碰共享集群，所以整个项目落在一次性 chaos-pull 集群——顺带体验"改节点容器运行时配置"的完整动作（这在真实私有化集群上是同一套操作）。

Q2：`kubectl set image` 换了镜像后 Pod 一直 Running 旧容器，pull 错误根本不出现？
镜像没变 tag 时 `IfNotPresent` 直接用缓存，pull 根本不发生。

复现 pull 故障必须让运行时真的去 registry：要么 tag 每次不同，要么显式 `imagePullPolicy: Always`（本项目两种都用了）。

Q3：Events 里 Pulling 和 Failed 交替出现、时间戳越来越远，正常吗？
正常，那是退避节奏：首次 ErrImagePull（立刻）→ BackOff 10s/20s/40s……递增。时间戳间隔本身是"仍在退避循环"的指纹，修复生效后新 Pod 不再有 Failed 行。

Q4：② 的 Secret 里 docker-server 写错了会怎样？
和没配一样——kubelet 按 server 字符串精确匹配凭证，`authreg:5000` 与 `authreg:5000/` 或带协议的形式都视为不同 server，匹配不上就回落到匿名拉取 → 401 原样复发。

排查凭证类问题，先解码 Secret 对照 server 字段原文：`kubectl get secret authcred -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d`。
