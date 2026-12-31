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
	"io"
	"log/slog"
	"strings"
	"sync"
	"testing"
	"time"

	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

type fakeDisc struct {
	mu  sync.Mutex
	gs  []GPU
	err error
}

func (f *fakeDisc) Discover() ([]GPU, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]GPU(nil), f.gs...), f.err
}

func testServer(gs []GPU) *pluginServer {
	return newPluginServer(&fakeDisc{gs: gs}, slog.New(slog.NewTextHandler(io.Discard, nil)), time.Second)
}

func healthy(bdf, grp string, numa int) GPU {
	return GPU{BDF: bdf, Group: grp, Driver: "vfio-pci", NUMA: numa,
		Domain: strings.SplitN(bdf, ":", 2)[0], Viable: true, GroupNode: true, BAROK: true, Healthy: true}
}

func TestAllocateMultiGPUAtomicAndDedup(t *testing.T) {
	s := testServer([]GPU{healthy("0000:01:00.0", "10", 0), healthy("0000:02:00.0", "11", 0)})
	resp, err := s.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{{DevicesIDs: []string{"0000:02:00.0", "0000:01:00.0"}}},
	})
	if err != nil {
		t.Fatalf("Allocate: %v", err)
	}
	cr := resp.ContainerResponses[0]
	if len(cr.Devices) != 4 {
		t.Fatalf("want 4 DeviceSpec (kvm + vfio container + 2 groups), got %d", len(cr.Devices))
	}
	seen := map[string]int{}
	for _, d := range cr.Devices {
		seen[d.ContainerPath]++
	}
	for p, n := range seen {
		if n != 1 {
			t.Fatalf("DeviceSpec %s duplicated %d times", p, n)
		}
	}
	if cr.Envs["GPU_BDF"] != "0000:01:00.0,0000:02:00.0" {
		t.Fatalf("GPU_BDF=%q", cr.Envs["GPU_BDF"])
	}
	if cr.Envs["VFIO_GROUPS"] != "10,11" || cr.Envs["GPU_COUNT"] != "2" {
		t.Fatalf("envs=%v", cr.Envs)
	}
	if cr.Envs["NVIDIA_VISIBLE_DEVICES"] != "void" {
		t.Fatalf("NVIDIA_VISIBLE_DEVICES must be void, got %q", cr.Envs["NVIDIA_VISIBLE_DEVICES"])
	}
}

func TestAllocateFailsWholeRequestWhenOneDeviceBad(t *testing.T) {
	bad := healthy("0000:02:00.0", "11", 0)
	bad.Healthy = false
	bad.Reason = "BAR unhealthy: MSI-X PBA in BAR0 but that BAR is unassigned"
	s := testServer([]GPU{healthy("0000:01:00.0", "10", 0), bad})
	_, err := s.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{{DevicesIDs: []string{"0000:01:00.0", "0000:02:00.0"}}},
	})
	if err == nil {
		t.Fatal("want error for partially unhealthy allocation")
	}
	if !strings.Contains(err.Error(), "0000:02:00.0") || !strings.Contains(err.Error(), "unhealthy") {
		t.Fatalf("error must name the bad device and reason, got %v", err)
	}
	t.Logf("atomic failure: %v", err)
}

func TestAllocateRejectsUnknownAndDuplicate(t *testing.T) {
	s := testServer([]GPU{healthy("0000:01:00.0", "10", 0)})
	if _, err := s.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{{DevicesIDs: []string{"0000:ff:00.0"}}},
	}); err == nil {
		t.Fatal("unknown device must fail")
	}
	if _, err := s.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{{DevicesIDs: []string{"0000:01:00.0", "0000:01:00.0"}}},
	}); err == nil {
		t.Fatal("duplicate device in one request must fail")
	}
}

func TestAllocateConcurrentSameDeviceRejected(t *testing.T) {
	s := testServer([]GPU{healthy("0000:01:00.0", "10", 0)})
	s.mu.Lock()
	s.inflight["0000:01:00.0"] = true
	s.mu.Unlock()
	_, err := s.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{{DevicesIDs: []string{"0000:01:00.0"}}},
	})
	if err == nil || !strings.Contains(err.Error(), "concurrently") {
		t.Fatalf("want concurrent-allocation rejection, got %v", err)
	}
}

func TestGetPreferredAllocationPrefersSameNUMA(t *testing.T) {
	s := testServer([]GPU{
		healthy("0000:01:00.0", "10", 0), healthy("0001:02:00.0", "20", 1), healthy("0000:03:00.0", "30", 0),
	})
	resp, err := s.GetPreferredAllocation(context.Background(), &pluginapi.PreferredAllocationRequest{
		ContainerRequests: []*pluginapi.ContainerPreferredAllocationRequest{{
			AvailableDeviceIDs:   []string{"0001:02:00.0", "0000:03:00.0", "0000:01:00.0"},
			MustIncludeDeviceIDs: []string{"0000:01:00.0"},
			AllocationSize:       2,
		}},
	})
	if err != nil {
		t.Fatalf("GetPreferredAllocation: %v", err)
	}
	got := resp.ContainerResponses[0].DeviceIDs
	if len(got) != 2 || got[0] != "0000:01:00.0" || got[1] != "0000:03:00.0" {
		t.Fatalf("want same-NUMA pick, got %v", got)
	}
}

func TestSnapshotPanicBecomesError(t *testing.T) {
	s := newPluginServer(panicDisc{}, slog.New(slog.NewTextHandler(io.Discard, nil)), time.Second)
	if _, err := s.snapshot(); err == nil {
		t.Fatal("panic in Discover must surface as error, not empty list")
	}
}

type panicDisc struct{}

func (panicDisc) Discover() ([]GPU, error) { panic("boom") }
