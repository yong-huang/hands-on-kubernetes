// dialprobe: TCP 拨号探针——每 1s 拨 TARGET(host:port), 打印 OK/FAIL + 错误原文。
// 用于 NetworkPolicy 边界的双向验证: 同一镜像、不同 label, 策略放行的能通、不放行的被拒。
package main

import (
	"fmt"
	"net"
	"os"
	"time"
)

func main() {
	target := os.Getenv("TARGET")
	if target == "" {
		target = "victim-api:80"
	}
	n := 0
	for {
		conn, err := net.DialTimeout("tcp", target, 3*time.Second)
		if err != nil {
			fmt.Printf("[%d] dial %s: FAIL %v\n", n, target, err)
		} else {
			conn.Close()
			fmt.Printf("[%d] dial %s: OK\n", n, target)
		}
		n++
		time.Sleep(1 * time.Second)
	}
}
