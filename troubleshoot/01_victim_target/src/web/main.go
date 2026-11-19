// victim-web：入口层。/ 返回标识页（证明 web 自身存活），/api/* 反向代理到 victim-api
// ——baseline 的全链路断言走 web→api→db 这条线，任何一环断链都会在 /api/* 上现形。
package main

import (
	"fmt"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"strings"
)

func main() {
	apiAddr := os.Getenv("API_ADDR")
	if apiAddr == "" {
		apiAddr = "victim-api"
	}
	target, err := url.Parse("http://" + apiAddr)
	if err != nil {
		log.Fatal(err)
	}
	proxy := httputil.NewSingleHostReverseProxy(target)
	origDirector := proxy.Director
	proxy.Director = func(r *http.Request) {
		origDirector(r)
		// /api/counter -> /counter：剥掉路由前缀，否则 api 收到未注册的 /api/* 返回 404
		r.URL.Path = strings.TrimPrefix(r.URL.Path, "/api")
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(w, "victim target online")
	})
	mux.Handle("/api/", proxy)
	log.Printf("victim-web listening on :8080, proxying /api/ -> %s", apiAddr)
	if err := http.ListenAndServe(":8080", mux); err != nil {
		log.Fatal(err)
	}
}
