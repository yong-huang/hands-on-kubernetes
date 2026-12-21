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

package controller

import (
	"context"
	"fmt"
	"strings"
	"time"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	logf "sigs.k8s.io/controller-runtime/pkg/log"

	kafkav1 "example.com/kafka-topic-operator/api/v1"
	"github.com/twmb/franz-go/pkg/kadm"
	"github.com/twmb/franz-go/pkg/kgo"
)

// KafkaTopicReconciler 管理 Kafka Topic 的生命周期（外部 API 管理模式）
type KafkaTopicReconciler struct {
	client.Client
	Scheme *runtime.Scheme
}

// +kubebuilder:rbac:groups=kafka.example.com,resources=kafkatopics,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups=kafka.example.com,resources=kafkatopics/status,verbs=get;update;patch

const kafkaTopicFinalizer = "kafka.example.com/finalizer"

// adminFor 按 CR 的 bootstrap 地址建 AdminClient(每次调谐独立建, 用完即关——
// 教学清晰优先; 生产可复用连接池并按 bootstrap 地址缓存)
func adminFor(bootstrap string) (*kadm.Client, func(), error) {
	cl, err := kgo.NewClient(kgo.SeedBrokers(strings.Split(bootstrap, ",")...))
	if err != nil {
		return nil, nil, err
	}
	// bootstrap 地址可达性快速探活: ping 3s, 失败立即暴露而不是等 API 超时
	pingCtx, pingCancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer pingCancel()
	cl.Ping(pingCtx)
	cleanup := func() { cl.Close() }
	return kadm.NewClient(cl), cleanup, nil
}

// Reconcile 管理 Kafka Topic 的声明式生命周期（真实 AdminClient 收敛外部集群）。
// 收敛回路与集群内 Operator 一致：查实际状态(Create/Alter) → 上报 status；
// 唯一区别是实际状态在 Kafka 里，删除靠 Finalizer 防孤儿。
func (r *KafkaTopicReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	logger := logf.FromContext(ctx).WithValues("kafkatopic", req.NamespacedName)

	var kt kafkav1.KafkaTopic
	if err := r.Get(ctx, req.NamespacedName, &kt); err != nil {
		if apierrors.IsNotFound(err) {
			return ctrl.Result{}, nil
		}
		return ctrl.Result{}, err
	}

	// 幂等补 Finalizer(外部资源防孤儿的关键)
	if controllerutil.AddFinalizer(&kt, kafkaTopicFinalizer) {
		return ctrl.Result{Requeue: true}, r.Update(ctx, &kt)
	}

	// 删除处理: 外部资源没清干净前, CR 不允许真正消失
	if !kt.DeletionTimestamp.IsZero() {
		adm, cleanup, err := adminFor(kt.Spec.BootstrapServers)
		if err != nil {
			return ctrl.Result{}, fmt.Errorf("admin client: %w", err)
		}
		defer cleanup()
		resp, err := adm.DeleteTopic(ctx, topicNameOf(&kt))
		if err != nil && !strings.Contains(fmt.Sprint(err), "Unknown topic") &&
			!strings.Contains(fmt.Sprint(err), "UnknownTopic") {
			setCondition(&kt, "Ready", metav1.ConditionFalse, "DeleteFailed",
				fmt.Sprintf("删除 topic 失败: %v", err))
			_ = r.Status().Update(ctx, &kt)
			return ctrl.Result{}, fmt.Errorf("delete topic: %w", err)
		}
		_ = resp
		logger.Info("外部 topic 已删除, 移除 finalizer", "topic", topicNameOf(&kt))
		if controllerutil.ContainsFinalizer(&kt, kafkaTopicFinalizer) {
			controllerutil.RemoveFinalizer(&kt, kafkaTopicFinalizer)
			return ctrl.Result{}, r.Update(ctx, &kt)
		}
		return ctrl.Result{}, nil
	}

	topicName := topicNameOf(&kt)
	adm, cleanup, err := adminFor(kt.Spec.BootstrapServers)
	if err != nil {
		setCondition(&kt, "Ready", metav1.ConditionFalse, "AdminClientFailed",
			fmt.Sprintf("AdminClient 建连失败: %v", err))
		_ = r.Status().Update(ctx, &kt)
		return ctrl.Result{}, fmt.Errorf("admin client: %w", err)
	}
	defer cleanup()

	// ---- 查实际状态: topic 是否存在 ----
	listed, err := adm.ListTopics(ctx)
	if err != nil {
		return ctrl.Result{}, fmt.Errorf("list topics: %w", err)
	}
	details, found := listed[topicName]

	// ---- 收敛: 不存在 → CreateTopic; 存在且分区增加 → UpdatePartitions ----
	if !found {
		configs := map[string]*string{}
		for k, v := range kt.Spec.Configs {
			val := v
			configs[k] = &val
		}
		if _, err := adm.CreateTopic(ctx, kt.Spec.Partitions,
			int16(kt.Spec.ReplicationFactor), configs, topicName); err != nil {
			setCondition(&kt, "Ready", metav1.ConditionFalse, "CreateFailed",
				fmt.Sprintf("创建 topic 失败: %v", err))
			_ = r.Status().Update(ctx, &kt)
			return ctrl.Result{}, fmt.Errorf("create topic: %w", err)
		}
		logger.Info("topic 已创建", "topic", topicName,
			"partitions", kt.Spec.Partitions, "rf", kt.Spec.ReplicationFactor)
	} else if int32(len(details.Partitions)) < kt.Spec.Partitions {
		// 分区扩容是单行道(只能增不能减) —— 缩减请求直接拒绝
		if _, err := adm.UpdatePartitions(ctx, int(kt.Spec.Partitions), topicName); err != nil {
			setCondition(&kt, "Ready", metav1.ConditionFalse, "AlterPartitionsFailed",
				fmt.Sprintf("扩容失败: %v", err))
			_ = r.Status().Update(ctx, &kt)
			return ctrl.Result{}, fmt.Errorf("alter partitions: %w", err)
		}
		logger.Info("分区已扩容", "topic", topicName, "to", kt.Spec.Partitions)
	} else if int32(len(details.Partitions)) > kt.Spec.Partitions {
		setCondition(&kt, "Ready", metav1.ConditionFalse, "ShrinkRejected",
			fmt.Sprintf("分区缩减是单行道: 实际 %d > 期望 %d, 请重建 topic",
				len(details.Partitions), kt.Spec.Partitions))
		_ = r.Status().Update(ctx, &kt)
		return ctrl.Result{RequeueAfter: 60 * time.Second}, nil
	}

	setCondition(&kt, "Ready", metav1.ConditionTrue, "TopicManaged",
		fmt.Sprintf("topic=%s partitions=%d RF=%d (真实 AdminClient 收敛)",
			topicName, kt.Spec.Partitions, kt.Spec.ReplicationFactor))
	kt.Status.Ready = true
	kt.Status.Message = ""
	if err := r.Status().Update(ctx, &kt); err != nil {
		return ctrl.Result{}, err
	}

	return ctrl.Result{}, nil
}

func topicNameOf(kt *kafkav1.KafkaTopic) string {
	if kt.Spec.TopicName != "" {
		return kt.Spec.TopicName
	}
	return kt.Name
}

func setCondition(kt *kafkav1.KafkaTopic, condType string, status metav1.ConditionStatus, reason, msg string) {
	meta.SetStatusCondition(&kt.Status.Conditions, metav1.Condition{
		Type: condType, Status: status, Reason: reason, Message: msg,
		ObservedGeneration: kt.Generation, LastTransitionTime: metav1.Now(),
	})
}

// SetupWithManager sets up the controller with the Manager.
func (r *KafkaTopicReconciler) SetupWithManager(mgr ctrl.Manager) error {
	return ctrl.NewControllerManagedBy(mgr).
		For(&kafkav1.KafkaTopic{}).
		Named("kafkatopic").
		Complete(r)
}
