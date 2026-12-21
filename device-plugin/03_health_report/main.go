// =============================================================================
// 03 · 健康上报传播链 —— 在 01 最小闭环上加 Unhealthy 状态通道
//
// 核心机制：Device.Health 字段是健康上报的入口。插件通过 ListAndWatch 流推送
// 设备清单的**更新帧**（把指定设备标 Unhealthy），kubelet 收到后：
//   ① allocatable 扣减该设备（8 → 7）
//   ② 后续 Allocate 只分 Healthy 设备（新 Pod 分不到坏设备 ID）
//   ③ 已运行的 Pod 不受影响（记账仍在，只是不再有新分配）
//
// 触发通道（教学选型）：轮询节点文件系统上的控制文件
//   /var/lib/kubelet/device-plugins/healthctl.json  内容: {"unhealthy":["fakegpu-3"]}
// 该目录经 hostPath 从节点侧直写（docker exec 写文件即触发），零额外依赖。
// 真实插件等价形态：NVML 回调/信号处理——通道不同，传播链路完全一致。
// =============================================================================
package main

import (
	"context"
	"encoding/json"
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
	resourceName   = "example.com/fakegpu"
	numDevices     = 8
	endpointSock   = pluginapi.DevicePluginPath + "fakegpu.sock"
	healthCtlFile  = pluginapi.DevicePluginPath + "healthctl.json" // hostPath 可直写
)

// fakePlugin 带健康状态：unhealthy 集合由控制文件驱动，ListAndWatch 流每 2s
// 重推当前清单（帧里带全量设备与健康位——协议允许增量，全量实现最简单）
type fakePlugin struct {
	pluginapi.UnimplementedDevicePluginServer
	unhealthy map[string]bool
}

// deviceList 生成当前健康状态下的设备清单
func (p *fakePlugin) deviceList() []*pluginapi.Device {
	devs := make([]*pluginapi.Device, 0, numDevices)
	for i := 0; i < numDevices; i++ {
		id := fmt.Sprintf("fakegpu-%d", i)
		health := pluginapi.Healthy
		if p.unhealthy[id] {
			health = pluginapi.Unhealthy
		}
		devs = append(devs, &pluginapi.Device{ID: id, Health: health})
	}
	return devs
}

func (p *fakePlugin) GetDevicePluginOptions(ctx context.Context, e *pluginapi.Empty) (*pluginapi.DevicePluginOptions, error) {
	return &pluginapi.DevicePluginOptions{}, nil
}

// ListAndWatch：每 2s 重推当前清单。健康位变化即产生"新帧"——kubelet 按
// Device.ID + Health 对比，Unhealthy 的设备从 allocatable 扣除。
func (p *fakePlugin) ListAndWatch(e *pluginapi.Empty, s pluginapi.DevicePlugin_ListAndWatchServer) error {
	if err := s.Send(&pluginapi.ListAndWatchResponse{Devices: p.deviceList()}); err != nil {
		return err
	}
	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ticker.C:
			if err := s.Send(&pluginapi.ListAndWatchResponse{Devices: p.deviceList()}); err != nil {
				return err
			}
		case <-s.Context().Done():   // 流关闭时退出
			return nil
		}
	}
	return nil
}

// Allocate：只注入 kubelet 分到的设备 ID。kubelet 只会把 Healthy 设备分进来，
// 所以 Allocate 侧无需再过滤——健康过滤发生在调度/设备管理侧。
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

// applyHealthCtl 读控制文件并刷新 unhealthy 集合；文件缺失/格式错 = 全部健康
func (p *fakePlugin) applyHealthCtl() {
	data, err := os.ReadFile(healthCtlFile)
	if err != nil {
		p.unhealthy = map[string]bool{}
		return
	}
	var ctl struct {
		Unhealthy []string `json:"unhealthy"`
	}
	if err := json.Unmarshal(data, &ctl); err != nil {
		p.unhealthy = map[string]bool{}
		return
	}
	p.unhealthy = map[string]bool{}
	for _, id := range ctl.Unhealthy {
		p.unhealthy[id] = true
	}
	fmt.Printf("healthctl applied: unhealthy=%v\\n", p.unhealthy)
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
	_ = os.Remove(endpointSock) // 清 stale socket
	lis, err := net.Listen("unix", endpointSock)
	if err != nil {
		panic(err)
	}
	p := &fakePlugin{unhealthy: map[string]bool{}}
	p.applyHealthCtl()

	srv := grpc.NewServer()
	pluginapi.RegisterDevicePluginServer(srv, p)
	go func() { _ = srv.Serve(lis) }()
	fmt.Printf("serving %s on %s\n", resourceName, endpointSock)

	// 控制文件轮询: 健康位变化由 ListAndWatch 流的周期重推送出(上方 ticker)
	go func() {
		for {
			time.Sleep(1 * time.Second)
			before := len(p.unhealthy)
			p.applyHealthCtl()
			if before != len(p.unhealthy) {
				fmt.Println("health state changed, next frame will carry it")
			}
		}
	}()

	for i := 0; i < 30; i++ {
		if err := register(); err == nil {
			fmt.Println("registered with kubelet")
			break
		} else {
			fmt.Printf("register retry %d: %v\n", i, err)
		}
		time.Sleep(3 * time.Second)
	}
	select {} // 主 goroutine 永久阻塞 = 流活着
}
