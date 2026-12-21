// 测试负载(04 定制): 打印环境变量 + 列出 /dev 内容。
// 断言点: ① FAKE_GPU_IDS 出现(Allocate 的 env 注入) ② /dev/fakedev-N 出现
// (Allocate 的 Devices bind-mount 注入) —— 两种注入姿势各有观测点。
package main

import (
	"fmt"
	"os"
)

func main() {
	for _, kv := range os.Environ() {
		if len(kv) > 6 && kv[:6] == "FAKE_G" {
			fmt.Println(kv)
		}
	}
	entries, err := os.ReadDir("/dev")
	if err != nil {
		fmt.Println("READDIR-FAIL /dev:", err)
		return
	}
	for _, e := range entries {
		info, _ := e.Info()
		fmt.Printf("/dev/%s (size=%d)\n", e.Name(), info.Size())
	}
}
