// 测试负载：打印全部环境变量后退出。
// device plugin 的 Allocate 注入的环境变量（FAKE_GPU_IDS）会出现在这里，
// 这是"分配真的发生了"最直接的观测点。静态编译 + FROM scratch，
// 避开国内拉不动 busybox/alpine 的镜像问题。
package main

import (
	"fmt"
	"os"
)

func main() {
	for _, kv := range os.Environ() {
		fmt.Println(kv)
	}
}
