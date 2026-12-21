# Runbook: NodeFilesystemAlmostFull

**severity**: warning ｜ **影响**: 节点磁盘

## 现象
文件系统可用空间 <10% 且分区可写。

## 排查
1. `df -h` 定位挂载点；2. `du` 找大文件；3. 判断是否日志/镜像膨胀。

## 处置
清理或扩容；若只读分区触发的是 NodeFilesystemReadonly 不同告警。
