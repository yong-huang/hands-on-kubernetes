// victim-api：业务层，依赖 victim-db。本文件内置后续故障项目的"接缝"（环境变量开关）：
//   PANIC_ON_START=1     启动即 panic（CrashLoop 型 1：进程自己崩）
//   EXIT_AFTER_SEC=N     启动 N 秒后 exit 1（CrashLoop 型 2：优雅退出失败语义）
//   LEAK_MB_PER_REQ=N    每个请求泄漏 N MiB（OOMKilled 项目的注入源）
//   DB_ADDR              db 服务地址，默认 victim-db:8080；manifest 注错即构成"依赖死锁"
// /counter GET 读计数、POST 递增——读写路径都打 db，是"api→db 链路"的探针。
package main

import (
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"strconv"
	"time"
)

var dbAddr string
var leaked [][]byte // 泄漏接缝的持有处：只进不出，RSS 随请求线性上涨

func main() {
	dbAddr = envOr("DB_ADDR", "victim-db")
	waitForDB() // 依赖就绪前不监听端口：db 不可达时表现为"无监听 → liveness 杀"，日志里有等待轨迹

	if os.Getenv("PANIC_ON_START") == "1" {
		log.Println("fault seam: PANIC_ON_START=1")
		panic("injected panic at startup (fault seam)")
	}
	if v := os.Getenv("EXIT_AFTER_SEC"); v != "" {
		n, _ := strconv.Atoi(v)
		log.Printf("fault seam: EXIT_AFTER_SEC=%d", n)
		go func() {
			time.Sleep(time.Duration(n) * time.Second)
			log.Println("fault seam: exiting 1 now")
			os.Exit(1)
		}()
	}
	leakPerReq, _ := strconv.Atoi(os.Getenv("LEAK_MB_PER_REQ"))

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		resp, err := http.Get("http://" + dbAddr + "/healthz")
		if err != nil || resp.StatusCode != 200 {
			http.Error(w, "db unreachable", http.StatusServiceUnavailable) // readiness 会因此摘掉 Pod
			return
		}
		fmt.Fprintln(w, "ok")
	})
	mux.HandleFunc("/counter", func(w http.ResponseWriter, r *http.Request) {
		if leakPerReq > 0 {
			// 故障接缝：请求即泄漏。三个缺一不可的要素：
			// ① 全局持有（append 到包级切片）——临时分配会被 GC 立即回收
			// ② 逐字节写入——大块 make 的零页是内核懒分配的, 不写入则 RSS/cgroup
			//    都不增长, "泄漏了却看不见内存涨"
			buf := make([]byte, leakPerReq*1024*1024)
			for i := range buf {
				buf[i] = byte(i)
			}
			leaked = append(leaked, buf)
		}
		switch r.Method {
		case http.MethodGet:
			val, err := dbGet("counter")
			if err != nil {
				http.Error(w, err.Error(), http.StatusServiceUnavailable)
				return
			}
			fmt.Fprint(w, val)
		case http.MethodPost:
			cur, err := dbGet("counter")
			if err != nil && err != errNotFound {
				http.Error(w, err.Error(), http.StatusServiceUnavailable)
				return
			}
			n := 0
			if cur != "" {
				n, _ = strconv.Atoi(cur)
			}
			next := strconv.Itoa(n + 1)
			if err := dbSet("counter", next); err != nil {
				http.Error(w, err.Error(), http.StatusServiceUnavailable)
				return
			}
			fmt.Fprint(w, next)
		}
	})
	log.Printf("victim-api listening on :8080 (db=%s, leakPerReq=%d)", dbAddr, leakPerReq)
	if err := http.ListenAndServe(":8080", mux); err != nil {
		log.Fatal(err)
	}
}

// waitForDB 轮询 db 直到就绪——依赖故障时日志会持续输出等待行，是项目 2"依赖死锁型"的指纹
func waitForDB() {
	client := http.Client{Timeout: 2 * time.Second}
	for i := 0; ; i++ {
		resp, err := client.Get("http://" + dbAddr + "/healthz")
		if err == nil && resp.StatusCode == 200 {
			_, _ = io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
			log.Printf("db ready after %d attempts", i+1)
			return
		}
		log.Printf("waiting for db at %s (attempt %d): %v", dbAddr, i+1, err)
		time.Sleep(2 * time.Second)
	}
}

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

var errNotFound = fmt.Errorf("not found")

func dbGet(key string) (string, error) {
	resp, err := http.Get("http://" + dbAddr + "/get?key=" + key)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode == 404 {
		return "", errNotFound
	}
	if resp.StatusCode != 200 {
		return "", fmt.Errorf("db status %d", resp.StatusCode)
	}
	b, err := io.ReadAll(resp.Body)
	return string(b), err
}

func dbSet(key, val string) error {
	resp, err := http.Post("http://"+dbAddr+"/set?key="+key+"&val="+val, "", nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return fmt.Errorf("db status %d", resp.StatusCode)
	}
	return nil
}
