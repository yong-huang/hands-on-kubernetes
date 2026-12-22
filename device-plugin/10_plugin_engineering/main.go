// 10 · 插件工程化 —— SIGTERM 优雅退出 + kubelet.sock watch 自动重注册 + 健康探针
//
// 在 01 最小闭环上加生产化姿态:
//   ① SIGTERM → GracefulStop + 删 socket 文件(不留 stale)
//   ② 轮询 watch /var/lib/kubelet/device-plugins/kubelet.sock 的 ctime 变化
//      → kubelet 重启后插件自动重注册(对照 kubernetes-sigs/sample-device-plugin)
//   ③ 启动时 stale socket 清理(01 已有) + 健康探针(http /healthz on 18080)
package main

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/health"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

const (
	resourceName = "example.com/fakegpu"
	numDevices   = 8
	endpointSock = pluginapi.DevicePluginPath + "fakegpu.sock"
	kubeletSock  = pluginapi.KubeletSocket
	probePort    = "18080"
)

type fakePlugin struct {
	pluginapi.UnimplementedDevicePluginServer
}

func (p *fakePlugin) GetDevicePluginOptions(ctx context.Context, e *pluginapi.Empty) (*pluginapi.DevicePluginOptions, error) {
	return &pluginapi.DevicePluginOptions{}, nil
}

func (p *fakePlugin) ListAndWatch(e *pluginapi.Empty, s pluginapi.DevicePlugin_ListAndWatchServer) error {
	devs := make([]*pluginapi.Device, 0, numDevices)
	for i := 0; i < numDevices; i++ {
		devs = append(devs, &pluginapi.Device{ID: fmt.Sprintf("fakegpu-%d", i), Health: pluginapi.Healthy})
	}
	if err := s.Send(&pluginapi.ListAndWatchResponse{Devices: devs}); err != nil {
		return err
	}
	for {
		time.Sleep(10 * time.Second)
		if err := s.Send(&pluginapi.ListAndWatchResponse{Devices: devs}); err != nil {
			return err
		}
	}
}

func (p *fakePlugin) Allocate(ctx context.Context, r *pluginapi.AllocateRequest) (*pluginapi.AllocateResponse, error) {
	resp := &pluginapi.AllocateResponse{}
	for _, req := range r.ContainerRequests {
		ids := make([]string, 0, len(req.DevicesIds))
		for _, d := range req.DevicesIds {
			ids = append(ids, d)
		}
		resp.ContainerResponses = append(resp.ContainerResponses, &pluginapi.ContainerAllocateResponse{
			Envs: map[string]string{"FAKE_GPU_IDS": fmt.Sprintf("%v", ids)},
		})
	}
	return resp, nil
}

func (p *fakePlugin) PreStartContainer(ctx context.Context, r *pluginapi.PreStartContainerRequest) (*pluginapi.PreStartContainerResponse, error) {
	return &pluginapi.PreStartContainerResponse{}, nil
}

func register() error {
	conn, err := grpc.NewClient("unix://"+kubeletSock,
		grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		return fmt.Errorf("dial kubelet: %w", err)
	}
	defer conn.Close()
	client := pluginapi.NewRegistrationClient(conn)
	_, err = client.Register(context.Background(), &pluginapi.RegisterRequest{
		Version:      pluginapi.Version,
		Endpoint:     filepath.Base(endpointSock),
		ResourceName: resourceName,
	})
	return err
}

// kubeletSockMtime: 取 kubelet.sock 的 ctime(MAC 端 ctime = inode 变化时间)
func kubeletSockMtime() int64 {
	fi, err := os.Stat(kubeletSock)
	if err != nil {
		return 0
	}
	st := fi.Sys().(*syscall.Stat_t)
	return int64(st.Ctim.Sec)
}

func main() {
	_ = os.Remove(endpointSock) // stale socket 清理
	lis, err := net.Listen("unix", endpointSock)
	if err != nil {
		panic(err)
	}

	p := &fakePlugin{}
	srv := grpc.NewServer()
	pluginapi.RegisterDevicePluginServer(srv, p)
	healthSrv := health.NewServer()
	healthpb.RegisterHealthServer(srv, healthSrv)
	healthSrv.SetServingStatus("deviceplugin", healthpb.HealthCheckResponse_SERVING)

	// 健康探针: HTTP /healthz(方便 k8s liveness httpGet)
	go func() {
		http.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
			fmt.Fprintln(w, "ok")
		})
		_ = http.ListenAndServe(":"+probePort, nil)
	}()

	go func() { _ = srv.Serve(lis) }()
	fmt.Printf("serving %s on %s (engineering mode)\n", resourceName, endpointSock)

	// 注册 + 启动 kubelet.sock watch 自愈循环
	if err := register(); err != nil {
		fmt.Printf("register: %v\n", err)
	}

	// kubelet.sock ctime watch: 变化 → kubelet 重启 → 自动重注册
	lastMtime := kubeletSockMtime()
	go func() {
		for {
			time.Sleep(2 * time.Second)
			m := kubeletSockMtime()
			if m != lastMtime {
				fmt.Printf("kubelet.sock ctime changed (%d→%d) → re-registering\n", lastMtime, m)
				lastMtime = m
				if err := register(); err != nil {
					fmt.Printf("re-register: %v\n", err)
				} else {
					fmt.Println("re-registered with kubelet")
				}
			}
		}
	}()

	// SIGTERM 优雅退出: GracefulStop + 删 socket
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	<-sig
	fmt.Println("SIGTERM received, graceful shutdown")
	healthSrv.SetServingStatus("deviceplugin", healthpb.HealthCheckResponse_NOT_SERVING)
	srv.GracefulStop()
	_ = os.Remove(endpointSock)
	fmt.Println("socket removed, exit clean")
}
