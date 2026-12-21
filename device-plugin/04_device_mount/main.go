// =============================================================================
// 04 · 真设备文件挂载 —— Allocate 的 Devices 注入(HostPath/ContainerPath)
//
// 健康上报(03)之后, 本实验回答"分配到底给了容器什么": Allocate 响应不止有
// Envs, 还有 Devices —— kubelet 把 HostPath 设备文件 bind-mount 进容器的
// ContainerPath。插件启动时在节点文件系统 mknod 创建 8 个 char 设备
// (主次设备号 1:3 与 /dev/null 同款, 即"零设备"的可读写别名), Allocate 按
// 分到的 ID 返回对应路径; mknod 失败则 fallback 到节点必然存在的 /dev/null。
// =============================================================================

package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

const (
	resourceName = "example.com/fakegpu"
	numDevices   = 8
	endpointSock = pluginapi.DevicePluginPath + "fakegpu.sock"
)

// fakePlugin: 启动时在节点 fs mknod 出 8 个设备文件(节点视角)。
// mknod 失败(权限/容器约束) → fallback 用 /dev/null(节点 fs 必然存在)。
type fakePlugin struct {
	pluginapi.UnimplementedDevicePluginServer
	nodeRoot string // 插件 pod 内看到的节点 fs 根(NODE_ROOT env, 默认 /)
	useMknod bool
}

func (p *fakePlugin) GetDevicePluginOptions(ctx context.Context, e *pluginapi.Empty) (*pluginapi.DevicePluginOptions, error) {
	return &pluginapi.DevicePluginOptions{}, nil
}

// ListAndWatch: 静态清单 8 台设备, 保持流打开(01 的结论)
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

// Allocate: 注入两样——① Envs(FAKE_GPU_IDS, 观测点) ② Devices(bind-mount:
// 节点 fs 的设备文件 → 容器 /dev/<id>)。kubelet 以节点 root 执行 bind-mount,
// 设备文件必须存在于节点 fs 上(插件已 mknod)。
func (p *fakePlugin) Allocate(ctx context.Context, r *pluginapi.AllocateRequest) (*pluginapi.AllocateResponse, error) {
	resp := &pluginapi.AllocateResponse{}
	for _, req := range r.ContainerRequests {
		ids := make([]string, 0, len(req.DevicesIds))
		for _, d := range req.DevicesIds {
			ids = append(ids, d)
		}
		car := &pluginapi.ContainerAllocateResponse{
			Envs: map[string]string{"FAKE_GPU_IDS": fmt.Sprintf("%v", ids)},
		}
		for _, id := range ids {
			car.Devices = append(car.Devices, &pluginapi.DeviceSpec{
				HostPath:      p.devPath(id),
				ContainerPath: "/dev/" + id,
				Permissions:   "rw",
			})
		}
		resp.ContainerResponses = append(resp.ContainerResponses, car)
	}
	return resp, nil
}

func (p *fakePlugin) PreStartContainer(ctx context.Context, r *pluginapi.PreStartContainerRequest) (*pluginapi.PreStartContainerResponse, error) {
	return &pluginapi.PreStartContainerResponse{}, nil
}

// devPath: 设备 ID 对应的节点侧文件路径(mknod 成功 → 自建设备; 否则 /dev/null)
func (p *fakePlugin) devPath(id string) string {
	if p.useMknod {
		return p.nodeRoot + "/var/lib/kubelet/device-plugins/" + id
	}
	return p.nodeRoot + "/dev/null"
}

// mknodDev: 在路径创建 char 设备(主次设备号 1:3 与 /dev/null 同款)——
// 需 root + CAP_MKNOD(插件 pod 配 privileged)
func mknodDev(path string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		return err
	}
	return unix.Mknod(path, unix.S_IFCHR|0666, int(unix.Mkdev(1, 3)))
}

// register: 插件 → kubelet 单向注册(方向: 插件连 kubelet, 之后 kubelet 反连)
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

	p := &fakePlugin{nodeRoot: os.Getenv("NODE_ROOT"), useMknod: true}
	if p.nodeRoot == "" {
		p.nodeRoot = "/" // kind 节点容器内根 = 节点 fs
	}

	// mknod: 节点 fs 创建 8 个设备文件(privileged pod); 任一失败即 fallback
	for i := 0; i < numDevices; i++ {
		id := fmt.Sprintf("fakegpu-%d", i)
		path := p.nodeRoot + "/var/lib/kubelet/device-plugins/" + id
		if err := mknodDev(path); err != nil {
			fmt.Printf("mknod %s fail: %v → fallback /dev/null\n", path, err)
			p.useMknod = false
			break
		}
		fmt.Printf("mknod %s ok\n", path)
	}

	srv := grpc.NewServer()
	pluginapi.RegisterDevicePluginServer(srv, p)
	go func() { _ = srv.Serve(lis) }()
	fmt.Printf("serving %s on %s (mknod=%v)\n", resourceName, endpointSock, p.useMknod)

	for i := 0; i < 30; i++ {
		if err := register(); err == nil {
			fmt.Println("registered with kubelet")
			break
		} else {
			fmt.Printf("register retry %d: %v\n", i, err)
		}
		time.Sleep(3 * time.Second)
	}
	select {}
}
