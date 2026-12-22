// 07 · NUMA 拓扑上报 —— Device.TopologyInfo(Nodes 列表)
//
// 8 台设备分别标到两个伪 NUMA 域: fakegpu-0..3 → NUMA 0, fakegpu-4..7 → NUMA 1。
// kind 单节点只有 1 个真实 NUMA 域——这里"谎报"以验证上报链路的完整可观测性
// (kubelet 收到 TopologyInfo 后在 describe node 的设备字段里透传)。
package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

const (
	resourceName = "example.com/fakegpu"
	numDevices   = 8
	endpointSock = pluginapi.DevicePluginPath + "fakegpu.sock"
)

type fakePlugin struct {
	pluginapi.UnimplementedDevicePluginServer
}

// deviceList: 每台设备带 TopologyInfo.Nodes = [numa_node_id]
func (p *fakePlugin) deviceList() []*pluginapi.Device {
	devs := make([]*pluginapi.Device, 0, numDevices)
	for i := 0; i < numDevices; i++ {
		numa := int32(0)
		if i >= 4 {
			numa = 1   // fakegpu-4..7 → NUMA 1
		}
		devs = append(devs, &pluginapi.Device{
			ID:     fmt.Sprintf("fakegpu-%d", i),
			Health: pluginapi.Healthy,
			Topology: &pluginapi.TopologyInfo{
				Nodes: []*pluginapi.NUMANode{{ID: int64(numa)}},
			},
		})
	}
	return devs
}

func (p *fakePlugin) GetDevicePluginOptions(ctx context.Context, e *pluginapi.Empty) (*pluginapi.DevicePluginOptions, error) {
	return &pluginapi.DevicePluginOptions{}, nil
}

func (p *fakePlugin) ListAndWatch(e *pluginapi.Empty, s pluginapi.DevicePlugin_ListAndWatchServer) error {
	if err := s.Send(&pluginapi.ListAndWatchResponse{Devices: p.deviceList()}); err != nil {
		return err
	}
	for {
		time.Sleep(10 * time.Second)
		if err := s.Send(&pluginapi.ListAndWatchResponse{Devices: p.deviceList()}); err != nil {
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
	_ = os.Remove(endpointSock)
	lis, err := net.Listen("unix", endpointSock)
	if err != nil {
		panic(err)
	}
	srv := grpc.NewServer()
	pluginapi.RegisterDevicePluginServer(srv, &fakePlugin{})
	go func() { _ = srv.Serve(lis) }()
	fmt.Printf("serving %s on %s (NUMA topology reported)\n", resourceName, endpointSock)
	for i := 0; i < 30; i++ {
		if err := register(); err == nil {
			fmt.Println("registered")
			break
		}
		time.Sleep(3 * time.Second)
	}
	select {}
}
