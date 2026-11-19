// dnsprobe: DNS 诊断探针——每 2s 对"短名/FQDN"各做一次解析，打印 Go 解析器的
// 原始错误文本（no such host / i/o timeout / connection refused 等）。
// 错误原文即指纹: 服务器地址、失败形态全在里面, 是 Pod 侧/CoreDNS 侧分诊的证据。
package main

import (
	"fmt"
	"net"
	"os"
	"time"
)

type probe struct {
	label string
	name  string
}

func main() {
	short := os.Getenv("SHORT_NAME")
	if short == "" {
		short = "victim-db"
	}
	fqdn := os.Getenv("FQDN_NAME")
	if fqdn == "" {
		fqdn = "victim-db.victim.svc.cluster.local"
	}
	probes := []probe{{"短名", short}, {"FQDN", fqdn}}
	n := 0
	for {
		for _, p := range probes {
			ips, err := net.LookupHost(p.name)
			if err != nil {
				fmt.Printf("[%d] %s(%s): FAIL %v\n", n, p.label, p.name, err)
			} else {
				fmt.Printf("[%d] %s(%s): OK %v\n", n, p.label, p.name, ips)
			}
		}
		n++
		time.Sleep(2 * time.Second)
	}
}
