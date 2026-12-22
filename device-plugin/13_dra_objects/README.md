# 13 · DRA 核心对象上手

## 探活

k8s 1.36 内置 DRA core API（resource.k8s.io/v1）——DeviceClass/ResourceClaim/ResourceSlice 均在册。dra-example-driver 镜像不可达（网络受限），完整流程降级。

```bash
./dra_check.sh    # API 在册探活
```

## DP vs DRA 对照表

| 维度 | device plugin | DRA |
|---|---|---|
| 上报 | Push(gRPC 流) | Pull(ResourceSlice API) |
| 分配时机 | kubelet 回调 Allocate | 调度器扩展 + driver 分配 |
| 调度 | 只看 allocatable 数字 | 拓扑/设备级选择 |
| 对象模型 | 节点级 gRPC 服务 | DeviceClass + ResourceClaim + ResourceSlice |
| 消费 | Pod limits 写资源键 | Pod resourceClaims 引用 |
| 隔离 | 记账隔离 | driver 定义约束(含 NUMA) |
