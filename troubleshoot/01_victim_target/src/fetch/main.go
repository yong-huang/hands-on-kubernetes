// victim-fetch：CronJob 的一次性任务体——POST /counter 递增一次并打印结果。
// 全静态二进制（无 shell、无 curl）：cron 成功与否本身就是"集群内 web→api→db 链路"的定时探针。
package main

import (
	"fmt"
	"io"
	"net/http"
	"os"
	"time"
)

func main() {
	addr := os.Getenv("WEB_ADDR")
	if addr == "" {
		addr = "victim-web"
	}
	client := http.Client{Timeout: 5 * time.Second}
	resp, err := client.Post("http://"+addr+"/api/counter", "", nil)
	if err != nil {
		fmt.Fprintf(os.Stderr, "fetch failed: %v\n", err)
		os.Exit(1)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	fmt.Printf("counter now = %s (status %d)\n", string(body), resp.StatusCode)
	if resp.StatusCode != 200 {
		os.Exit(1)
	}
}
