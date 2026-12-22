// Copyright 2026 The data-on-ack Authors.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package main

import (
	"context"
	"fmt"
	"log/slog"
	"sort"
	"strings"
	"sync"
	"time"

	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

// discoverer 抽象设备发现，便于单元测试注入。
type discoverer interface {
	Discover() ([]GPU, error)
}

// pluginServer 实现 kubelet device plugin v1beta1。
// 设计边界：只读 sysfs 报告设备，Allocate 只返回 DeviceSpec/Env，不做任何 bind/unbind。
type pluginServer struct {
	pluginapi.UnimplementedDevicePluginServer
	disc        discoverer
	driverName  string
	log         *slog.Logger
	watchPeriod time.Duration

	mu sync.Mutex
	// inflight 只在单次 Allocate 处理期间置位，用于拒绝「同一张卡被并发重复分配」。
	// 它不是长期租约：kubelet 维护真正的分配账本，DP 侧只做这层二次校验，Allocate 返回即清理。
	inflight map[string]bool
	lastSig  string
}

func newPluginServer(d discoverer, log *slog.Logger, period time.Duration) *pluginServer {
	return &pluginServer{disc: d, driverName: "vfio-pci", log: log, watchPeriod: period, inflight: map[string]bool{}}
}

func (s *pluginServer) GetDevicePluginOptions(ctx context.Context, _ *pluginapi.Empty) (*pluginapi.DevicePluginOptions, error) {
	return &pluginapi.DevicePluginOptions{
		PreStartRequired:                false,
		GetPreferredAllocationAvailable: true,
	}, nil
}

func (s *pluginServer) snapshot() (gs []GPU, err error) {
	defer func() {
		if r := recover(); r != nil {
			s.log.Error("discover panic recovered", "panic", r)
			gs, err = nil, fmt.Errorf("discover panic: %v", r)
		}
	}()
	return s.disc.Discover()
}

func (s *pluginServer) setSig(sig string) {
	s.mu.Lock()
	s.lastSig = sig
	s.mu.Unlock()
}

func (s *pluginServer) getSig() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.lastSig
}

func toDevices(gs []GPU) []*pluginapi.Device {
	out := make([]*pluginapi.Device, 0, len(gs))
	for _, g := range gs {
		health := pluginapi.Healthy
		if !g.Healthy {
			health = pluginapi.Unhealthy
		}
		dev := &pluginapi.Device{ID: g.BDF, Health: health}
		if g.NUMA >= 0 {
			dev.Topology = &pluginapi.TopologyInfo{
				Nodes: []*pluginapi.NUMANode{{ID: int64(g.NUMA)}},
			}
		}
		out = append(out, dev)
	}
	return out
}

// ListAndWatch：首次全量，之后按固定周期比对签名，有变化（新增/消失/健康态翻转）才推送。
func (s *pluginServer) ListAndWatch(_ *pluginapi.Empty, stream pluginapi.DevicePlugin_ListAndWatchServer) (err error) {
	// 流式 RPC 不在 unary 拦截器覆盖范围内，这里单独 recover，避免单次异常打崩整个进程。
	defer func() {
		if r := recover(); r != nil {
			s.log.Error("listandwatch panic recovered", "panic", r)
			err = fmt.Errorf("listandwatch panic: %v", r)
		}
	}()
	gs, err := s.snapshot()
	if err != nil {
		return fmt.Errorf("initial discover: %w", err)
	}
	if err := stream.Send(&pluginapi.ListAndWatchResponse{Devices: toDevices(gs)}); err != nil {
		return err
	}
	s.setSig(signature(gs))
	s.log.Info("listandwatch initial", "count", len(gs), "devices", describe(gs))

	period := s.watchPeriod
	if period <= 0 {
		period = 5 * time.Second
	}
	t := time.NewTicker(period)
	defer t.Stop()
	for {
		select {
		case <-stream.Context().Done():
			s.log.Info("listandwatch stream closed", "err", stream.Context().Err())
			return nil
		case <-t.C:
			cur, err := s.snapshot()
			if err != nil {
				s.log.Error("discover failed, keep last list", "err", err)
				continue
			}
			sig := signature(cur)
			if sig == s.getSig() {
				continue
			}
			s.log.Info("device set changed, pushing update", "before", describe(gs), "after", describe(cur))
			if err := stream.Send(&pluginapi.ListAndWatchResponse{Devices: toDevices(cur)}); err != nil {
				return err
			}
			s.setSig(sig)
			gs = cur
		}
	}
}

// Allocate：多卡原子分配。任何一张卡不可用 → 整个请求失败，并说明是哪张卡、什么原因。
func (s *pluginServer) Allocate(ctx context.Context, req *pluginapi.AllocateRequest) (*pluginapi.AllocateResponse, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	gs, err := s.snapshot()
	if err != nil {
		return nil, fmt.Errorf("discover: %w", err)
	}
	byID := indexByBDF(gs)

	// 先整体校验（含跨容器请求的去重），全部通过再产出响应，避免半分配。
	seen := map[string]bool{}
	for i, cr := range req.ContainerRequests {
		if len(cr.DevicesIDs) == 0 {
			return nil, fmt.Errorf("container[%d]: empty device request", i)
		}
		for _, id := range cr.DevicesIDs {
			if seen[id] {
				return nil, fmt.Errorf("device %s requested twice in one allocation", id)
			}
			seen[id] = true
			g, ok := byID[id]
			if !ok {
				return nil, fmt.Errorf("device %s not found: not a %s-bound GPU on this node (check prebind)", id, s.driverName)
			}
			if !g.Healthy {
				return nil, fmt.Errorf("device %s unhealthy: %s", id, g.Reason)
			}
		}
	}

	s.mu.Lock()
	for id := range seen {
		if s.inflight[id] {
			s.mu.Unlock()
			return nil, fmt.Errorf("device %s is being allocated concurrently, retry", id)
		}
	}
	for id := range seen {
		s.inflight[id] = true
	}
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		for id := range seen {
			delete(s.inflight, id)
		}
		s.mu.Unlock()
	}()

	resp := &pluginapi.AllocateResponse{}
	for _, cr := range req.ContainerRequests {
		out := &pluginapi.ContainerAllocateResponse{
			Envs: map[string]string{
				// 节点默认 runtime 可能是 nvidia-container-runtime；填 BDF 会让它去 NVML 找卡从而报
				// unknown device。置 void 关闭其注入，改由本插件的 DeviceSpec 放行设备。
				"NVIDIA_VISIBLE_DEVICES": "void",
			},
		}
		var bdfs, groups []string
		devSeen := map[string]bool{}
		addDev := func(host, container string) {
			if devSeen[container] {
				return
			}
			devSeen[container] = true
			out.Devices = append(out.Devices, &pluginapi.DeviceSpec{
				HostPath: host, ContainerPath: container, Permissions: "rw",
			})
		}
		// 共享设备只返回一次
		addDev("/dev/kvm", "/dev/kvm")
		addDev("/dev/vfio/vfio", "/dev/vfio/vfio")
		ids := append([]string(nil), cr.DevicesIDs...)
		sort.Strings(ids)
		for _, id := range ids {
			g := byID[id]
			addDev("/dev/vfio/"+g.Group, "/dev/vfio/"+g.Group)
			bdfs = append(bdfs, g.BDF)
			groups = append(groups, g.Group)
		}
		out.Envs["GPU_BDF"] = strings.Join(bdfs, ",")
		out.Envs["VFIO_GPU_BDF"] = strings.Join(bdfs, ",")
		out.Envs["VFIO_GROUPS"] = strings.Join(groups, ",")
		out.Envs["GPU_COUNT"] = fmt.Sprint(len(bdfs))
		resp.ContainerResponses = append(resp.ContainerResponses, out)
		s.log.Info("allocate ok", "bdfs", bdfs, "groups", groups, "deviceSpecs", len(out.Devices))
	}
	return resp, nil
}

// GetPreferredAllocation：多卡时优先同 NUMA、同 PCI 域，减少跨 socket 访问开销。
func (s *pluginServer) GetPreferredAllocation(ctx context.Context, req *pluginapi.PreferredAllocationRequest) (*pluginapi.PreferredAllocationResponse, error) {
	gs, err := s.snapshot()
	if err != nil {
		return nil, err
	}
	byID := indexByBDF(gs)
	resp := &pluginapi.PreferredAllocationResponse{}
	for _, cr := range req.ContainerRequests {
		avail := append([]string(nil), cr.AvailableDeviceIDs...)
		// 丢弃未知 ID，避免下游拿到不存在的设备
		known := make([]string, 0, len(avail))
		for _, id := range avail {
			if _, ok := byID[id]; ok {
				known = append(known, id)
			} else {
				s.log.Warn("preferred allocation: unknown device id ignored", "id", id)
			}
		}
		avail = known
		sort.SliceStable(avail, func(i, j int) bool {
			a, b := byID[avail[i]], byID[avail[j]]
			if a.NUMA != b.NUMA {
				return a.NUMA < b.NUMA
			}
			if a.Domain != b.Domain {
				return a.Domain < b.Domain
			}
			return a.BDF < b.BDF
		})
		picked := make([]string, 0, cr.AllocationSize)
		in := map[string]bool{}
		for _, p := range cr.MustIncludeDeviceIDs {
			if int32(len(picked)) >= cr.AllocationSize {
				s.log.Warn("preferred allocation: mustInclude truncated to allocation size",
					"allocationSize", cr.AllocationSize)
				break
			}
			if _, ok := byID[p]; !ok {
				s.log.Warn("preferred allocation: unknown mustInclude id ignored", "id", p)
				continue
			}
			if in[p] {
				continue
			}
			picked = append(picked, p)
			in[p] = true
		}
		// 以 mustInclude 的 NUMA 为锚点优先补齐
		anchor := -1
		if len(picked) > 0 {
			anchor = byID[picked[0]].NUMA
		}
		for _, pass := range []int{0, 1} {
			for _, id := range avail {
				if int32(len(picked)) >= cr.AllocationSize {
					break
				}
				if in[id] {
					continue
				}
				if pass == 0 && anchor >= 0 && byID[id].NUMA != anchor {
					continue
				}
				picked = append(picked, id)
				in[id] = true
			}
		}
		resp.ContainerResponses = append(resp.ContainerResponses,
			&pluginapi.ContainerPreferredAllocationResponse{DeviceIDs: picked})
	}
	return resp, nil
}

func (s *pluginServer) PreStartContainer(ctx context.Context, _ *pluginapi.PreStartContainerRequest) (*pluginapi.PreStartContainerResponse, error) {
	return &pluginapi.PreStartContainerResponse{}, nil
}

func describe(gs []GPU) string {
	var parts []string
	for _, g := range gs {
		h := "Healthy"
		if !g.Healthy {
			h = "Unhealthy(" + g.Reason + ")"
		}
		parts = append(parts, g.BDF+"/grp"+g.Group+"/"+h)
	}
	return strings.Join(parts, " ")
}
