// =============================================================================
// 02 · dp_probe —— device plugin 协议探针(跑在节点容器里, 与 kubelet 同文件系统)
//
// 为什么不用 grpcurl 反射: kubelet 的 device-plugin gRPC 服务不支持 reflection,
// grpcurl list 对 kubelet.sock / 插件 socket 都会失败 —— 本探针用与插件同源的
// proto 客户端直连插件 socket, 等价于"带 proto 的 grpcurl", 且只读不改状态。
//
// 用法: dp_probe -sock /var/lib/kubelet/device-plugins/fakegpu.sock -hold 5
// 输出: ListAndWatch 首帧的设备清单(ID/健康/拓扑), 以及 hold 秒内心跳帧是否有变
// =============================================================================
package main

import (
	"context"
	"flag"
	"fmt"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

func main() {
	sock := flag.String("sock", "/var/lib/kubelet/device-plugins/fakegpu.sock", "插件 unix socket")
	hold := flag.Int("hold", 5, "首帧后保持流观察的秒数")
	flag.Parse()

	fmt.Printf("dial unix://%s\n", *sock)
	conn, err := grpc.NewClient("unix:"+*sock,
		grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		fmt.Printf("DIAL-FAIL %v\n", err)
		return
	}
	defer conn.Close()

	ctx, cancel := context.WithTimeout(context.Background(),
		time.Duration(*hold+5)*time.Second)
	defer cancel()

	client := pluginapi.NewDevicePluginClient(conn)
	stream, err := client.ListAndWatch(ctx, &pluginapi.Empty{})
	if err != nil {
		fmt.Printf("LISTANDWATCH-FAIL %v\n", err)
		return
	}

	deadline := time.Now().Add(time.Duration(*hold) * time.Second)
	frames := 0
	for {
		resp, err := stream.Recv()
		if err != nil {
			fmt.Printf("STREAM-ERR %v\n", err)
			return
		}
		frames++
		fmt.Printf("frame#%d: %d devices\n", frames, len(resp.Devices))
		for _, d := range resp.Devices {
			fmt.Printf("  id=%s health=%s topology=%v\n", d.ID, d.Health, d.Topology != nil)
		}
		if time.Now().After(deadline) {
			fmt.Printf("PROBE-OK frames=%d\n", frames)
			return
		}
	}
}
