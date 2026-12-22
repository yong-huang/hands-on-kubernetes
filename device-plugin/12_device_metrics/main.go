// 12 · 设备监控 —— 插件侧 Prometheus 指标(ListAndWatch/Allocate 事件驱动)
//
// 指标随事件更新:
//   fakegpu_healthy          gauge  ListAndWatch 推送后更新(Healthy 设备数)
//   fakegpu_allocated        gauge  Allocate 回调后更新(已分配设备数)
//   fakegpu_allocate_duration_seconds  histogram  Allocate 处理延迟
package main

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

const (
	resourceName = "example.com/fakegpu"
	numDevices   = 8
	endpointSock = pluginapi.DevicePluginPath + "fakegpu.sock"
	metricsPort  = "9101"
)

// 手写 Prometheus text format(零依赖): scratch 容器无 client_golang 的最优解
var (
	mu         sync.Mutex
	healthy    = 8.0
	allocated  = 0.0
	allocDurMs = 0.0
)

func metricsText() string {
	mu.Lock()
	defer mu.Unlock()
	return "# HELP fakegpu_healthy Healthy fake GPU devices\n" +
		"# TYPE fakegpu_healthy gauge\n" +
		fmt.Sprintf("fakegpu_healthy %g\n", healthy) +
		"# HELP fakegpu_allocated Allocated fake GPU devices\n" +
		"# TYPE fakegpu_allocated gauge\n" +
		fmt.Sprintf("fakegpu_allocated %g\n", allocated) +
		"# HELP fakegpu_allocate_duration_ms Allocate duration in ms\n" +
		"# TYPE fakegpu_allocate_duration_ms gauge\n" +
		fmt.Sprintf("fakegpu_allocate_duration_ms %g\n", allocDurMs)
}

type fakePlugin struct {
	pluginapi.UnimplementedDevicePluginServer
	allocated int32
}

func (p *fakePlugin) GetDevicePluginOptions(ctx context.Context, e *pluginapi.Empty) (*pluginapi.DevicePluginOptions, error) {
	return &pluginapi.DevicePluginOptions{}, nil
}

func (p *fakePlugin) ListAndWatch(e *pluginapi.Empty, s pluginapi.DevicePlugin_ListAndWatchServer) error {
	devs := make([]*pluginapi.Device, 0, numDevices)
	for i := 0; i < numDevices; i++ {
		devs = append(devs, &pluginapi.Device{ID: fmt.Sprintf("fakegpu-%d", i), Health: pluginapi.Healthy})
	}
	mu.Lock()
	healthy = float64(numDevices)
	mu.Unlock()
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
	start := time.Now()
	resp := &pluginapi.AllocateResponse{}
	for _, req := range r.ContainerRequests {
		ids := make([]string, 0, len(req.DevicesIds))
		for _, d := range req.DevicesIds {
			ids = append(ids, d)
		}
		p.allocated += int32(len(ids))
		mu.Lock()
		allocated = float64(p.allocated)
		mu.Unlock()
		resp.ContainerResponses = append(resp.ContainerResponses, &pluginapi.ContainerAllocateResponse{
			Envs: map[string]string{"FAKE_GPU_IDS": fmt.Sprintf("%v", ids)},
		})
	}
	mu.Lock()
	allocDurMs = float64(time.Since(start).Microseconds())
	mu.Unlock()
	return resp, nil
}

func (p *fakePlugin) PreStartContainer(ctx context.Context, r *pluginapi.PreStartContainerRequest) (*pluginapi.PreStartContainerResponse, error) {
	return &pluginapi.PreStartContainerResponse{}, nil
}

func register() error {
	conn, err := grpc.NewClient("unix://"+pluginapi.KubeletSocket,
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

func main() {

	// 指标端口
	go func() {
		http.HandleFunc("/metrics", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, metricsText())
	})
		_ = http.ListenAndServe(":"+metricsPort, nil)
	}()

	_ = os.Remove(endpointSock)
	lis, err := net.Listen("unix", endpointSock)
	if err != nil {
		panic(err)
	}
	srv := grpc.NewServer()
	pluginapi.RegisterDevicePluginServer(srv, &fakePlugin{})
	go func() { _ = srv.Serve(lis) }()
	fmt.Printf("serving %s on %s (metrics on :%s)\n", resourceName, endpointSock, metricsPort)
	for i := 0; i < 30; i++ {
		if err := register(); err == nil {
			fmt.Println("registered")
			break
		}
		time.Sleep(3 * time.Second)
	}
	select {}
}
