#!/usr/bin/env bash
# =============================================================================
# CDI 规范文件生成器 —— 按 CDI 规范(container-device-interface v0.6.0)输出
# JSON, 放到 /var/run/cdi/(containerd 默认目录)即被识别
# 本脚本演示产物形态(节点上执行): 8 台 fakegpu 各一份设备条目
# =============================================================================
set -euo pipefail
NODE=${1:-k8s-learn-worker}
docker exec "$NODE" sh -c 'mkdir -p /var/run/cdi && cat > /var/run/cdi/example.com-fakegpu.json' <<'SPEC'
{
  "cdiVersion": "0.6.0",
  "kind": "example.com/fakegpu",
  "devices": [
    {"name": "fakegpu-0", "containerEdits": {"deviceNodes": [{"path": "/dev/null"}]}},
    {"name": "fakegpu-1", "containerEdits": {"deviceNodes": [{"path": "/dev/null"}]}},
    {"name": "fakegpu-2", "containerEdits": {"deviceNodes": [{"path": "/dev/null"}]}},
    {"name": "fakegpu-3", "containerEdits": {"deviceNodes": [{"path": "/dev/null"}]}},
    {"name": "fakegpu-4", "containerEdits": {"deviceNodes": [{"path": "/dev/null"}]}},
    {"name": "fakegpu-5", "containerEdits": {"deviceNodes": [{"path": "/dev/null"}]}},
    {"name": "fakegpu-6", "containerEdits": {"deviceNodes": [{"path": "/dev/null"}]}},
    {"name": "fakegpu-7", "containerEdits": {"deviceNodes": [{"path": "/dev/null"}]}}
  ]
}
SPEC
echo "CDI 规范文件已写入节点 /var/run/cdi/example.com-fakegpu.json"
echo "下一步: 节点 containerd config.toml 开启 enable_cdi = true 后重启 containerd"
