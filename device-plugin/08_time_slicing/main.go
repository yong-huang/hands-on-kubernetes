// 08 · time-slicing 模拟 —— 一张物理卡拆成 N 个逻辑份额
//
// NVIDIA k8s-device-plugin 的 time-slicing 本质是"记账放大":
// 4 台物理设备 × REPLICAS=2 → 上报 8 台逻辑设备(ID 形如 phys0-logical1)
// Allocate 时把物理卡归属注入 env —— 记账隔离 ≠ 算力隔离(诚实边界)。
package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

const (
	resourceName = "example.com/fakegpu"
	numPhysical  = 4
	endpointSock = pluginapi.DevicePluginPath + "fakegpu.sock"
)

type fakePlugin struct {
	pluginapi.UnimplementedDevicePluginServer
	replicas int   // 每台物理卡的逻辑份额数
}

func (p *fakePlugin) GetDevicePluginOptions(ctx context.Context, e *pluginapi.Empty) (*pluginapi.DevicePluginOptions, error) {
	return &pluginapi.DevicePluginOptions{}, nil
}

func (p *fakePlugin) ListAndWatch(e *pluginapi.Empty, s pluginapi.DevicePlugin_ListAndWatchServer) error {
	devs := make([]*pluginapi.Device, 0, numPhysical*p.replicas)
	for phys := 0; phys < numPhysical; phys++ {
		for log := 0; log < p.replicas; log++ {
			devs = append(devs, &pluginapi.Device{
				ID:     fmt.Sprintf("phys%d-logical%d", phys, log),
				Health: pluginapi.Healthy,
			})
		}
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

// Allocate: 注入 FAKE_GPU_IDS(逻辑 ID) + FAKE_PHYSICAL_ID(物理归属)。
// 多个逻辑份额映射同一物理卡 —— 记账隔离, 算力共享(诚实边界)。
func (p *fakePlugin) Allocate(ctx context.Context, r *pluginapi.AllocateRequest) (*pluginapi.AllocateResponse, error) {
	resp := &pluginapi.AllocateResponse{}
	for _, req := range r.ContainerRequests {
		ids := make([]string, 0, len(req.DevicesIds))
		for _, d := range req.DevicesIds {
			ids = append(ids, d)
		}
		resp.ContainerResponses = append(resp.ContainerResponses, &pluginapi.ContainerAllocateResponse{
			Envs: map[string]string{
				"FAKE_GPU_IDS":      fmt.Sprintf("%v", ids),
				"FAKE_PHYSICAL_IDS": physicalsOf(ids),
			},
		})
	}
	return resp, nil
}

// physicalsOf: 从逻辑 ID 提取物理卡编号集合
func physicalsOf(logicalIDs []string) string {
	seen := map[string]bool{}
	for _, id := range logicalIDs {
		// "phys0-logical2" → "phys0"
		for i := len(id) - 1; i >= 0; i-- {
			if id[i:i+1] == "-" {
				seen[id[:i]] = true
				break
			}
		}
	}
	keys := make([]string, 0, len(seen))
	for k := range seen {
		keys = append(keys, k)
	}
	return fmt.Sprintf("%v", keys)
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
	replicas := 2   // 默认 4 物理 × 2 逻辑 = 8 逻辑卡
	if v, ok := os.LookupEnv("REPLICAS"); ok {
		if n, err := strconv.Atoi(v); err == nil && n > 0 {
			replicas = n
		}
	}
	_ = os.Remove(endpointSock)
	lis, err := net.Listen("unix", endpointSock)
	if err != nil {
		panic(err)
	}
	p := &fakePlugin{replicas: replicas}
	srv := grpc.NewServer()
	pluginapi.RegisterDevicePluginServer(srv, p)
	go func() { _ = srv.Serve(lis) }()
	fmt.Printf("serving %s on %s (replicas=%d, total logical=%d)\n",
		resourceName, endpointSock, replicas, numPhysical*replicas)
	for i := 0; i < 30; i++ {
		if err := register(); err == nil {
			fmt.Println("registered")
			break
		}
		time.Sleep(3 * time.Second)
	}
	select {}
}
