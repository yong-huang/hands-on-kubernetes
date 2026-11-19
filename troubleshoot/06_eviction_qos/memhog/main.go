// memhog: 内存占用器——按块分配并逐字节写入(触碰页面), 达到 TARGET MiB 后保持。
// 双重身份: MEMHOG 项目的压力源(Guaranteed 1900Mi) / 06 的 BestEffort 金丝雀(MEMHOLD=5)。
// 分配必须写入: 大块 make 的零页是懒分配的, 不写入则 RSS/cgroup 都不涨(05 的教训)。
package main

import (
	"fmt"
	"os"
	"strconv"
	"time"
)

func main() {
	target, _ := strconv.Atoi(os.Getenv("MEMHOLD"))
	if target <= 0 {
		target = 5
	}
	var held [][]byte
	blk := 100 // 每块 100MiB, 逐字节写入逼内核真分配
	n := 0
	for totalMiB(target) > len(held)*blk {
		buf := make([]byte, blk*1024*1024)
		for i := range buf {
			buf[i] = byte(i)
		}
		held = append(held, buf)
		n++
		fmt.Printf("memhog: holding %d MiB\n", len(held)*blk)
		time.Sleep(2 * time.Second)
	}
	fmt.Printf("memhog: target %d MiB reached, holding forever\n", target)
	for {
		time.Sleep(60 * time.Second)
		_ = held // 保持引用, 防止被优化
		_ = n
	}
}

func totalMiB(target int) int { return target }
