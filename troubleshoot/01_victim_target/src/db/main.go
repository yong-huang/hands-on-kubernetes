// victim-db：挂在 PVC 上的极简 KV 存储（StatefulSet，单副本）。
// 数据内存态 + 每次写入同步落盘到 /data/kv.json（写临时文件再原子 rename），
// 重启后读回——排障时用它验证"数据是否真的没丢"。
package main

import (
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"sync"
)

const dataPath = "/data/kv.json"

type store struct {
	mu sync.Mutex
	m  map[string]string
}

func (s *store) load() {
	s.m = map[string]string{}
	b, err := os.ReadFile(dataPath)
	if err != nil {
		return // 首次启动无数据文件属正常
	}
	_ = json.Unmarshal(b, &s.m)
}

// save 先写同目录临时文件再 rename，避免半写状态（PVC 类故障排查的对照基准）
func (s *store) save() error {
	b, err := json.Marshal(s.m)
	if err != nil {
		return err
	}
	tmp := filepath.Join(filepath.Dir(dataPath), ".kv.json.tmp")
	if err := os.WriteFile(tmp, b, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, dataPath)
}

func (s *store) handlers() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprintln(w, "ok")
	})
	mux.HandleFunc("/set", func(w http.ResponseWriter, r *http.Request) {
		key, val := r.URL.Query().Get("key"), r.URL.Query().Get("val")
		if key == "" {
			http.Error(w, "key required", http.StatusBadRequest)
			return
		}
		s.mu.Lock()
		s.m[key] = val
		err := s.save()
		s.mu.Unlock()
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		fmt.Fprintln(w, "saved")
	})
	mux.HandleFunc("/get", func(w http.ResponseWriter, r *http.Request) {
		key := r.URL.Query().Get("key")
		s.mu.Lock()
		val, ok := s.m[key]
		s.mu.Unlock()
		if !ok {
			http.Error(w, "not found", http.StatusNotFound)
			return
		}
		fmt.Fprint(w, val)
	})
	return mux
}

func main() {
	if err := os.MkdirAll(filepath.Dir(dataPath), 0o755); err != nil {
		log.Fatalf("create data dir: %v", err) // PVC 未挂上时在这里失败——启动即崩，日志可见
	}
	s := &store{}
	s.load()
	log.Printf("victim-db listening on :8080, %d keys loaded from %s", len(s.m), dataPath)
	if err := http.ListenAndServe(":8080", s.handlers()); err != nil {
		log.Fatal(err)
	}
}
