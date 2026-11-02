# targets/ —— file_sd 动态目标清单目录

`prometheus.sh dynamic` 会在运行时写入 `local.yml`（内容指向 pyshop-api-2:8000），
Prometheus 的 file_sd 机制扫描本目录并在 ≤2 个抓取周期内把新目标转为 up。

**不要手工编辑这里的文件**——它们是脚本的运行时产物（.gitignore 不屏蔽，
保留最后一次演示的现场供复查）。
