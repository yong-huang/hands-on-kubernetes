// =============================================================================
// 05 · CDI 设备注入 —— AllocateResponse.CDIDeviceSpecs(新一代容器设备接口)
//
// CDI(Container Device Interface)规范: 插件生成 JSON 规范文件放在
// /var/run/cdi/ 或 /etc/cdi/, Allocate 返回 CDIDeviceSpecs 引用规范名,
// containerd 在创建容器时按规范注入(env/设备/挂载)。
//
// 开工探活结果(2026-12-22): kind 节点 containerd 未启用 CDI
// (crictl info 无 cdiIndex, /var/run/cdi 与 /etc/cdi 均不存在)——
// 需改节点 containerd 配置并重建集群(计划 fallback 条款)。
// 本实验交付: ① CDIDeviceSpecs 注入代码(编译通过, 生产可用形态)
//            ② CDI JSON 规范文件生成器(产物落盘, 格式与 NVIDIA 插件一致)
//            ③ 探活结论 + 启用路径(README)
// =============================================================================

// 极简假 GPU device plugin：向上报 8 台 example.com/fakegpu 设备的最小闭环实现。
//
// 覆盖 v1beta1 三大接口：
//   Register      —— 插件主动向 kubelet 注册自己（方向是插件连 kubelet，不是相反）
//   ListAndWatch  —— 服务端推送设备清单的常驻流（流关闭 = 插件消失 = 容量归零）
//   Allocate      —— Pod 真正调度到本节点后，kubelet 回调它拿"注入物"（这里是环境变量）
//
// 环境变量 STREAM_MODE 控制踩坑对照实验：
//   hold  （默认）发完设备清单后保持流打开并周期心跳 —— 正确姿势
//   close 发完设备清单立刻 return 关闭流           —— kubelet 视为插件消失，容量归 0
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
	// 资源键必须带域名（形如 vendor.com/name），这是扩展资源的准入规则；
	// 裸名（如 "gpu"）会被调度器拒绝
	resourceName = "example.com/fakegpu"
	numDevices   = 8
	// 插件自己的 gRPC socket 必须建在这个目录下，kubelet 才找得到
	// （该目录经 hostPath 挂载，通向节点真实文件系统，见 manifests/10_plugin.yaml）
	endpointSock = pluginapi.DevicePluginPath + "fakegpu.sock"
)

// fakePlugin 实现 v1beta1 DevicePluginServer 的四个方法。
type fakePlugin struct {
	pluginapi.UnimplementedDevicePluginServer
}

// GetDevicePluginOptions：握手时 kubelet 会先问"你支持哪些可选特性"，
// 本插件全用默认值，返回空选项即可。
func (p *fakePlugin) GetDevicePluginOptions(ctx context.Context, e *pluginapi.Empty) (*pluginapi.DevicePluginOptions, error) {
	return &pluginapi.DevicePluginOptions{}, nil
}

// ListAndWatch：把设备清单推给 kubelet 的常驻流。
// 关键：这个函数一旦 return，gRPC 流就关闭，kubelet 会把该资源的容量清零——
// 所以正确姿势是发完清单后阻塞住（这里用周期心跳保持流活跃）。
func (p *fakePlugin) ListAndWatch(e *pluginapi.Empty, s pluginapi.DevicePlugin_ListAndWatchServer) error {
	devs := make([]*pluginapi.Device, 0, numDevices)
	for i := 0; i < numDevices; i++ {
		// Health 字段是健康上报的入口：Unhealthy 设备会被 kubelet 从可分配里扣掉
		devs = append(devs, &pluginapi.Device{ID: fmt.Sprintf("fakegpu-%d", i), Health: pluginapi.Healthy})
	}
	if err := s.Send(&pluginapi.ListAndWatchResponse{Devices: devs}); err != nil {
		return err
	}
	if os.Getenv("STREAM_MODE") == "close" {
		fmt.Println("STREAM_MODE=close: 发完清单立刻关流（踩坑对照实验）")
		return nil // 流关闭 -> kubelet 视插件已消失 -> 容量归 0
	}
	for { // 正确姿势：周期重发同一份清单，既保持流打开，也留出健康状态更新通道
		time.Sleep(10 * time.Second)
		if err := s.Send(&pluginapi.ListAndWatchResponse{Devices: devs}); err != nil {
			return err
		}
	}
}

// Allocate：Pod 被调度到本节点后，kubelet 按容器逐个回调，把设备分配结果告诉插件，
// 插件返回"注入物"。本插件只注入环境变量 FAKE_GPU_IDS——这是验收时观测
// "Allocate 真的被调用过"的最直接证据。生产插件在这里返回设备文件挂载或 CDI 规格。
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
		// CDI 注入: 按分到的设备 ID 引用 CDI 规范名(规范文件由 CDI 生成器产出)
		for _, id := range ids {
			car.CdiDevices = append(car.CdiDevices, &pluginapi.CDIDevice{
				Name: fmt.Sprintf("example.com/fakegpu=%s", id),
			})
		}
		resp.ContainerResponses = append(resp.ContainerResponses, car)
	}
	return resp, nil
}

// PreStartContainer：声明了 PreStartRequired 时容器启动前的钩子；本插件未声明，
// 空实现即可（gRPC 服务端要求方法齐全）。
func (p *fakePlugin) PreStartContainer(ctx context.Context, r *pluginapi.PreStartContainerRequest) (*pluginapi.PreStartContainerResponse, error) {
	return &pluginapi.PreStartContainerResponse{}, nil
}

// register 向 kubelet 的注册 socket 报上自己的名字。
// 注意方向：注册是插件 -> kubelet 单向调用，之后 kubelet 反过来连插件的 socket。
func register() error {
	conn, err := grpc.NewClient("unix://"+pluginapi.KubeletSocket,
		grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		return fmt.Errorf("dial kubelet: %w", err)
	}
	defer conn.Close()
	client := pluginapi.NewRegistrationClient(conn)
	_, err = client.Register(context.Background(), &pluginapi.RegisterRequest{
		Version:      pluginapi.Version, // API 版本，必须与 kubelet 支持的版本一致
		Endpoint:     filepath.Base(endpointSock),
		ResourceName: resourceName,
	})
	return err
}

func main() {
	_ = os.Remove(endpointSock) // 清掉上次异常退出残留的 stale socket，否则 listen 报 address already in use
	lis, err := net.Listen("unix", endpointSock)
	if err != nil {
		panic(err)
	}
	srv := grpc.NewServer()
	pluginapi.RegisterDevicePluginServer(srv, &fakePlugin{})
	go func() { _ = srv.Serve(lis) }()
	fmt.Printf("serving %s on %s (STREAM_MODE=%s)\n", resourceName, endpointSock, os.Getenv("STREAM_MODE"))

	// kubelet 可能在插件之后才就绪，注册带重试（kubelet 重启后的自动重注册是项目 2 的内容）
	for i := 0; i < 30; i++ {
		if err := register(); err == nil {
			fmt.Println("registered with kubelet")
			break
		} else {
			fmt.Printf("register retry %d: %v\n", i, err)
		}
		time.Sleep(3 * time.Second)
	}
	select {} // 主 goroutine 永久阻塞，进程活着 = socket 活着
}
