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
	"encoding/binary"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
)

// GPU 发现：只读 sysfs，绝不 bind/unbind。
// 判定「可直通」的四个条件：
//  1. vendor 匹配（默认 0x10de NVIDIA）、class 为 0x0300xx/0x0302xx（VGA/3D）
//  2. 当前驱动 == vfio-pci（绑定由预绑流程负责，本插件不改绑定）
//  3. 有 IOMMU group，且 group 内所有设备都已交给 vfio-pci（或无驱动）→ group viable
//  4. /dev/vfio/<group> 设备节点存在（否则标 Unhealthy，等预绑/udev 补齐）
//  5. /dev/kvm 存在（KVM 不可用时直通没有意义，直接标 Unhealthy）
//  6. BAR 健康：已实现的内存 BAR 地址非 0；能读到完整配置空间时再校验 MSI-X PBA 落点
//
// 关于 MSI-X 校验的能力自适应（重要）：
//   - BAR 地址门禁只读 sysfs 的 `resource`，**任何权限下都生效**。
//   - 读 `config` 时，没有 CAP_SYS_ADMIN 的进程只能拿到前 64 字节，无法遍历 capability 链表。
//     此时**跳过** MSI-X 分支并打一条 Warn（一次性），不静默假装校验过。
//   - 出厂 DaemonSet 默认 `capabilities: {drop:["ALL"], add:["SYS_ADMIN"]}`（仍 privileged:false），
//     MSI-X 分支生效；若自行去掉该能力，则自动降级为只做 BAR 地址校验。
//   - 两条 Unhealthy 文案与分支一一对应，不混用：
//     size==0 → "MSI-X PBA in BAR%d but that BAR is unassigned"
//     size>0 且越界 → "MSI-X PBA offset 0x%x outside BAR%d (size 0x%x)"

type GPU struct {
	BDF       string   `json:"bdf"`
	Group     string   `json:"iommuGroup"`
	Driver    string   `json:"driver"`
	Vendor    string   `json:"vendor"`
	Class     string   `json:"class"`
	NUMA      int      `json:"numaNode"`
	Domain    string   `json:"pciDomain"`
	Members   []string `json:"groupMembers"`
	Viable    bool     `json:"groupViable"`
	GroupNode bool     `json:"groupNodeExists"`
	BAROK     bool     `json:"barHealthy"`
	MSIXCheck string   `json:"msixCheck"` // done | skipped-truncated-config | no-msix | no-cap-list
	Healthy   bool     `json:"healthy"`
	Reason    string   `json:"reason,omitempty"`
}

type Discoverer struct {
	Sysfs     string // /sys
	DevDir    string // /dev
	Vendor    string // 0x10de
	Driver    string // vfio-pci
	RequireOK bool   // group 内必须全部 vfio-pci/无驱动
	Log       *slog.Logger

	truncWarnOnce sync.Once
}

func (d *Discoverer) logger() *slog.Logger {
	if d.Log != nil {
		return d.Log
	}
	return slog.Default()
}

func readTrim(p string) (string, error) {
	b, err := os.ReadFile(p)
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(b)), nil
}

func (d *Discoverer) driverOf(bdf string) string {
	l, err := os.Readlink(filepath.Join(d.Sysfs, "bus/pci/devices", bdf, "driver"))
	if err != nil {
		return ""
	}
	return filepath.Base(l)
}

// Discover 返回所有「匹配 vendor/class 且已绑定目标驱动」的 GPU，按 BDF 排序。
// 返回值同时包含不健康项（Healthy=false + Reason），便于 ListAndWatch 上报 Unhealthy。
func (d *Discoverer) Discover() ([]GPU, error) {
	devGlob := filepath.Join(d.Sysfs, "bus/pci/devices", "*")
	paths, err := filepath.Glob(devGlob)
	if err != nil {
		return nil, fmt.Errorf("glob %s: %w", devGlob, err)
	}
	sort.Strings(paths)
	var out []GPU
	for _, p := range paths {
		bdf := filepath.Base(p)
		vendor, err := readTrim(filepath.Join(p, "vendor"))
		if err != nil || !strings.EqualFold(vendor, d.Vendor) {
			continue
		}
		class, _ := readTrim(filepath.Join(p, "class"))
		if !strings.HasPrefix(class, "0x0300") && !strings.HasPrefix(class, "0x0302") {
			continue
		}
		drv := d.driverOf(bdf)
		if drv != d.Driver {
			continue // 只广告已绑定 vfio-pci 的卡
		}
		g := GPU{BDF: bdf, Driver: drv, Vendor: vendor, Class: class, NUMA: -1,
			Domain: strings.SplitN(bdf, ":", 2)[0]}
		if n, err := readTrim(filepath.Join(p, "numa_node")); err == nil {
			if v, err := strconv.Atoi(n); err == nil {
				g.NUMA = v
			} else {
				d.logger().Warn("parse numa_node failed, treat as unknown", "bdf", bdf, "value", n, "err", err)
			}
		}
		gp, err := os.Readlink(filepath.Join(p, "iommu_group"))
		if err != nil {
			g.Reason = "no iommu_group (IOMMU disabled?)"
			out = append(out, g)
			continue
		}
		g.Group = filepath.Base(gp)
		members, _ := filepath.Glob(filepath.Join(d.Sysfs, "kernel/iommu_groups", g.Group, "devices", "*"))
		for _, m := range members {
			g.Members = append(g.Members, filepath.Base(m))
		}
		sort.Strings(g.Members)
		g.Viable = true
		var bad []string
		for _, m := range g.Members {
			md := d.driverOf(m)
			if md != d.Driver && md != "pci-stub" && md != "" {
				g.Viable = false
				bad = append(bad, m+"("+md+")")
			}
		}
		node := filepath.Join(d.DevDir, "vfio", g.Group)
		if st, err := os.Stat(node); err == nil && (st.Mode()&os.ModeCharDevice) != 0 {
			g.GroupNode = true
		}
		kvmOK := false
		if st, err := os.Stat(filepath.Join(d.DevDir, "kvm")); err == nil && (st.Mode()&os.ModeCharDevice) != 0 {
			kvmOK = true
		}
		barOK, barReason, msixState := d.barHealth(bdf)
		g.BAROK = barOK
		g.MSIXCheck = msixState
		switch {
		case !g.Viable:
			g.Reason = "iommu group " + g.Group + " not viable, foreign driver on: " + strings.Join(bad, ",")
		case !g.GroupNode:
			g.Reason = "missing device node " + node
		case !kvmOK:
			g.Reason = "missing /dev/kvm (KVM unavailable on this node)"
		case !barOK:
			g.Reason = "BAR unhealthy: " + barReason
		default:
			g.Healthy = true
		}
		out = append(out, g)
	}
	return out, nil
}

// barHealth 校验设备的 BAR 是否真的可用。掉链重枚举后可能出现：
//
//   - 大 BAR 地址为 0（内核没重新分配）
//   - Resizable BAR 掉回最小档，导致 MSI-X PBA 落在 BAR 之外
//
// 这两种情况下 QEMU 会报 "MSIX PBA outside of specified BAR" 或无法映射 BAR，
// 因此必须在广告 Healthy 之前拦下来，不要把坏卡发给业务。
//
// 返回 (是否健康, 不健康原因, MSI-X 校验状态)。状态取值：
//
//	done                      已完成校验
//	skipped-truncated-config  配置空间被内核截断（无 CAP_SYS_ADMIN），已跳过并告警
//	no-cap-list               设备没有 capability 列表
//	no-msix                   设备没有 MSI-X capability
//	truncated-msix-entry      MSI-X 条目超出可读范围
//
// 能力自适应：BAR 地址门禁只读 sysfs 的 resource 文件，任何权限下都生效；
// MSI-X 分支需要完整配置空间（>64 字节），即需要 CAP_SYS_ADMIN。
// 出厂 DaemonSet 默认 drop ALL + add SYS_ADMIN（仍非特权），MSI-X 分支生效。
// 若自行去掉 SYS_ADMIN，则跳过 MSI-X 分支并打一条一次性 Warn，只剩 BAR 地址校验；
// 此时「BAR 地址非 0 但 ReBAR 掉档导致 PBA 越界」的坏卡会被判成健康。
func (d *Discoverer) barHealth(bdf string) (bool, string, string) {
	base := filepath.Join(d.Sysfs, "bus/pci/devices", bdf)
	raw, err := os.ReadFile(filepath.Join(base, "resource"))
	if err != nil {
		return false, "cannot read resource: " + err.Error(), "no-msix"
	}
	type bar struct{ start, end, flags uint64 }
	var bars []bar
	for idx, line := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
		f := strings.Fields(line)
		if len(f) < 3 {
			d.logger().Warn("unexpected resource line, skipped", "bdf", bdf, "line", idx)
			bars = append(bars, bar{0, 0, 0})
			continue
		}
		s, e1 := strconv.ParseUint(strings.TrimPrefix(f[0], "0x"), 16, 64)
		e, e2 := strconv.ParseUint(strings.TrimPrefix(f[1], "0x"), 16, 64)
		fl, e3 := strconv.ParseUint(strings.TrimPrefix(f[2], "0x"), 16, 64)
		if e1 != nil || e2 != nil || e3 != nil {
			d.logger().Warn("parse resource line failed, treat BAR as absent", "bdf", bdf, "line", idx)
			bars = append(bars, bar{0, 0, 0})
			continue
		}
		// flags==0 表示该 BAR 未实现；64 位 BAR 的高 32 位占位行同样为 0。
		// 其余一律记录 flags，交由下面统一判据处理（与 gpu-recover.sh / preflight 保持一致）。
		bars = append(bars, bar{s, e, fl})
	}
	for i, b := range bars {
		if i > 5 {
			break // 0..5 是 BAR，6 是 Expansion ROM
		}
		// 统一判据：**flags≠0 且 start==0 即坏**，不看 end。
		// 这样 start=end=0 的未分配 BAR 也会被拦下，与 shell 侧 awk 判据完全一致。
		if b.flags != 0 && b.start == 0 {
			return false, fmt.Sprintf("BAR%d implemented but address is 0 (not assigned after re-enumeration)", i), "no-msix"
		}
	}
	cfg, err := os.ReadFile(filepath.Join(base, "config"))
	if err != nil {
		d.logger().Warn("cannot read PCI config space, MSI-X PBA check skipped", "bdf", bdf, "err", err)
		return true, "", "skipped-truncated-config"
	}
	if len(cfg) < 66 {
		d.truncWarnOnce.Do(func() {
			d.logger().Warn("PCI config space truncated by kernel; MSI-X PBA check skipped. "+
				"BAR address gating stays active. To enable MSI-X checking, add capability SYS_ADMIN "+
				"to the device-plugin container (still privileged:false).",
				"bdf", bdf, "configBytes", len(cfg))
		})
		return true, "", "skipped-truncated-config"
	}
	status := binary.LittleEndian.Uint16(cfg[0x06:])
	if status&0x10 == 0 {
		return true, "", "no-cap-list"
	}
	ptr := cfg[0x34] & 0xfc
	for n := 0; n < 48 && ptr >= 0x40 && int(ptr)+2 <= len(cfg); n++ {
		id := cfg[ptr]
		if id == 0x11 { // MSI-X
			if int(ptr)+12 > len(cfg) {
				d.logger().Warn("MSI-X entry beyond readable config space, check skipped", "bdf", bdf, "ptr", ptr)
				return true, "", "truncated-msix-entry"
			}
			pba := binary.LittleEndian.Uint32(cfg[int(ptr)+8:])
			bir := int(pba & 0x7)
			off := uint64(pba &^ 0x7)
			if bir >= len(bars) {
				return false, fmt.Sprintf("MSI-X PBA references BAR%d which is not present", bir), "done"
			}
			b := bars[bir]
			size := uint64(0)
			if b.end >= b.start && b.end != 0 {
				size = b.end - b.start + 1
			}
			if size == 0 {
				return false, fmt.Sprintf("MSI-X PBA in BAR%d but that BAR is unassigned", bir), "done"
			}
			if off+8 > size {
				return false, fmt.Sprintf("MSI-X PBA offset 0x%x outside BAR%d (size 0x%x)", off, bir, size), "done"
			}
			return true, "", "done"
		}
		if id == 0xff {
			break
		}
		ptr = cfg[ptr+1] & 0xfc
	}
	return true, "", "no-msix"
}

func indexByBDF(gs []GPU) map[string]GPU {
	m := make(map[string]GPU, len(gs))
	for _, g := range gs {
		m[g.BDF] = g
	}
	return m
}

// signature 用于 ListAndWatch 判断是否需要推送增量（含健康态变化）。
func signature(gs []GPU) string {
	var b strings.Builder
	for _, g := range gs {
		fmt.Fprintf(&b, "%s|%s|%t|%s;", g.BDF, g.Group, g.Healthy, g.Reason)
	}
	return b.String()
}
