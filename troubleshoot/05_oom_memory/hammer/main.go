// hammer: 按 1s 间隔 GET victim-api 的 /counter——每次请求都会触发泄漏接缝，
// 是 OOM 项目的"流量发生器"。静态二进制 + FROM scratch（镜像纪律同全仓）。
package main

import (
	"fmt"
	"io"
	"net/http"
	"os"
	"time"
)

func main() {
	addr := os.Getenv("TARGET")
	if addr == "" {
		addr = "victim-api"
	}
	client := &http.Client{Timeout: 5 * time.Second}
	n := 0
	for {
		resp, err := client.Get("http://" + addr + "/counter")
		if err != nil {
			fmt.Printf("hammer #%d: %v\n", n, err)
		} else {
			_, _ = io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
			fmt.Printf("hammer #%d: %d\n", n, resp.StatusCode)
		}
		n++
		time.Sleep(1 * time.Second)
	}
}
