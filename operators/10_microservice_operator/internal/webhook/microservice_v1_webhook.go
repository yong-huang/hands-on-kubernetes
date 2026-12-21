/*
Copyright 2026.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package webhook

import (
	"context"
	"fmt"

	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/webhook/admission"

	platformv1 "example.com/microservice-operator/api/v1"
)

// MicroServiceCustomValidator 准入校验：把"能跑"的 CR 挡在"不合格"的入口。
// 规则（labs/21 Kyverno 思路的 operator 原生版）：
//   1) 禁止 latest/未打标签镜像 —— 不可复现的部署必须被拒在 API 层
//   2) replicas >= 1 —— 平台 API 不接受"幽灵服务"
// +kubebuilder:webhook:path=/validate-platform-example-com-v1-microservice,mutating=false,failurePolicy=fail,sideEffects=None,groups=platform.example.com,resources=microservices,verbs=create;update,versions=v1,name=vmicroservice.platform.example.com,admissionReviewVersions=v1
type MicroServiceCustomValidator struct{}

// SetupMicroServiceWebhookWithManager 注册校验 webhook
// (controller-runtime v0.24 泛型签名: NewWebhookManagedBy(mgr, &T{}))
func SetupMicroServiceWebhookWithManager(mgr ctrl.Manager) error {
	return ctrl.NewWebhookManagedBy(mgr, &platformv1.MicroService{}).
		WithValidator(&MicroServiceCustomValidator{}).
		Complete()
}

func validateMicroService(ms *platformv1.MicroService) error {
	image := ms.Spec.Image
	// 未打标签 = 默认 latest；两者都不可复现
	if image == "" {
		return fmt.Errorf("镜像为空: 请显式指定版本 tag(如 nginx:1.27)")
	}
	// 从尾部找 tag 分隔符 ':' —— 途中遇到 '/' 说明是 registry 端口, 即无 tag
	colon := -1
	for i := len(image) - 1; i >= 0; i-- {
		if image[i] == ':' {
			colon = i
			break
		}
		if image[i] == '/' {
			break
		}
	}
	if colon == -1 || image[colon+1:] == "latest" {
		return fmt.Errorf("镜像 %q 不可复现: 禁止 latest/未打版本 tag, 请显式指定(如 nginx:1.27)", image)
	}
	if ms.Spec.Replicas != nil && *ms.Spec.Replicas < 1 {
		return fmt.Errorf("replicas=%d 不合法: 平台 API 要求至少 1 个副本", *ms.Spec.Replicas)
	}
	return nil
}

func (v *MicroServiceCustomValidator) ValidateCreate(_ context.Context, ms *platformv1.MicroService) (admission.Warnings, error) {
	if err := validateMicroService(ms); err != nil {
		return nil, err
	}
	return nil, nil
}

func (v *MicroServiceCustomValidator) ValidateUpdate(_ context.Context, _, newMs *platformv1.MicroService) (admission.Warnings, error) {
	if err := validateMicroService(newMs); err != nil {
		return nil, err
	}
	return nil, nil
}

func (v *MicroServiceCustomValidator) ValidateDelete(_ context.Context, _ *platformv1.MicroService) (admission.Warnings, error) {
	return nil, nil
}
