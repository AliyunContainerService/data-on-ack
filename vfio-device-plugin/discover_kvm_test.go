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
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// charDevTarget 返回一个「无需 root 即可引用的字符设备」。
// 测试不能 mknod，因此用符号链接指向 /dev/null：os.Stat 会跟随链接并识别为字符设备，
// 与真实 /dev/kvm、/dev/vfio/<group> 的判定路径完全一致。
func charDevTarget(t *testing.T) string {
	t.Helper()
	const p = "/dev/null"
	fi, err := os.Stat(p)
	if err != nil || fi.Mode()&os.ModeCharDevice == 0 {
		t.Skipf("%s 不是字符设备，跳过（该测试需要类 Unix 环境）", p)
	}
	return p
}

type fixtureOpt struct {
	bdfs        []string
	kvm         string // "char" | "missing" | "regular"
	groupNode   bool
	groupDriver string // 组内另一设备的驱动；空表示组内只有该卡
}

// newDiscoverFixture 造一棵最小 sysfs + dev 树，供 Discover 级别的测试使用。
func newDiscoverFixture(t *testing.T, o fixtureOpt) (sysfs, dev string) {
	t.Helper()
	root := t.TempDir()
	sysfs = filepath.Join(root, "sys")
	dev = filepath.Join(root, "dev")
	mustMkdir := func(p string) {
		if err := os.MkdirAll(p, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	mustWrite := func(p, s string) {
		if err := os.WriteFile(p, []byte(s), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	mustLink := func(target, link string) {
		if err := os.Symlink(target, link); err != nil {
			t.Fatal(err)
		}
	}
	mustMkdir(filepath.Join(dev, "vfio"))
	drivers := filepath.Join(sysfs, "bus/pci/drivers")
	mustMkdir(filepath.Join(drivers, "vfio-pci"))
	mustMkdir(filepath.Join(drivers, "pcieport"))

	for i, bdf := range o.bdfs {
		d := filepath.Join(sysfs, "bus/pci/devices", bdf)
		mustMkdir(d)
		mustWrite(filepath.Join(d, "vendor"), "0x10de\n")
		mustWrite(filepath.Join(d, "class"), "0x030200\n")
		mustWrite(filepath.Join(d, "numa_node"), "0\n")
		// BAR0 已分配（64MiB），其余占位；config 只给 64 字节 → MSI-X 分支按设计跳过
		res := "0x0000026000000000 0x0000026003ffffff 0x000000000014220c\n"
		for k := 1; k < 7; k++ {
			res += "0x0000000000000000 0x0000000000000000 0x0000000000000000\n"
		}
		mustWrite(filepath.Join(d, "resource"), res)
		mustWrite(filepath.Join(d, "config"), strings.Repeat("\x00", 64))
		mustLink(filepath.Join(drivers, "vfio-pci"), filepath.Join(d, "driver"))

		grp := strconv.Itoa(10 + i)
		gdir := filepath.Join(sysfs, "kernel/iommu_groups", grp)
		mustMkdir(filepath.Join(gdir, "devices"))
		mustLink(gdir, filepath.Join(d, "iommu_group"))
		mustLink(d, filepath.Join(gdir, "devices", bdf))
		if o.groupDriver != "" {
			// 组内再放一个绑在 pcieport 上的上游桥，制造 not viable
			bridge := filepath.Join(sysfs, "bus/pci/devices", "0000:ec:00."+strconv.Itoa(i))
			mustMkdir(bridge)
			mustLink(filepath.Join(drivers, o.groupDriver), filepath.Join(bridge, "driver"))
			mustLink(bridge, filepath.Join(gdir, "devices", filepath.Base(bridge)))
		}
		if o.groupNode {
			mustLink(charDevTarget(t), filepath.Join(dev, "vfio", grp))
		}
	}
	switch o.kvm {
	case "char":
		mustLink(charDevTarget(t), filepath.Join(dev, "kvm"))
	case "regular":
		mustWrite(filepath.Join(dev, "kvm"), "not a device\n")
	case "missing":
		// 不创建
	}
	return sysfs, dev
}

// TestDiscoverKvmGate 是 Discover 级别的表驱动测试：
// 门禁把 /dev/kvm 存在当 Healthy 前提，若 DaemonSet 未挂宿主 /dev/kvm，
// 容器自己的 /dev 里没有该节点，会导致**全部卡 Unhealthy → allocatable=0 → 业务 Pod 永久 Pending**。
func TestDiscoverKvmGate(t *testing.T) {
	cases := []struct {
		name        string
		opt         fixtureOpt
		wantHealthy int
		wantReason  string // 非空时要求所有设备的 Reason 都包含它
	}{
		{
			name:        "kvm 存在：两张卡都 Healthy，不因该项判坏",
			opt:         fixtureOpt{bdfs: []string{"0000:01:00.0", "0000:02:00.0"}, kvm: "char", groupNode: true},
			wantHealthy: 2,
		},
		{
			name:        "kvm 缺失：全部 Unhealthy，原因可读",
			opt:         fixtureOpt{bdfs: []string{"0000:01:00.0", "0000:02:00.0"}, kvm: "missing", groupNode: true},
			wantHealthy: 0,
			wantReason:  "missing /dev/kvm",
		},
		{
			name:        "kvm 是普通文件：同样判坏（必须是字符设备）",
			opt:         fixtureOpt{bdfs: []string{"0000:01:00.0"}, kvm: "regular", groupNode: true},
			wantHealthy: 0,
			wantReason:  "missing /dev/kvm",
		},
		{
			name:        "kvm 存在但组节点缺失：报组节点缺失（判定优先级）",
			opt:         fixtureOpt{bdfs: []string{"0000:01:00.0"}, kvm: "char", groupNode: false},
			wantHealthy: 0,
			wantReason:  "missing device node",
		},
		{
			name:        "kvm 存在但组不可用：报组不可用，不是 kvm 的问题",
			opt:         fixtureOpt{bdfs: []string{"0000:01:00.0"}, kvm: "char", groupNode: true, groupDriver: "pcieport"},
			wantHealthy: 0,
			wantReason:  "not viable",
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			sysfs, dev := newDiscoverFixture(t, c.opt)
			d := &Discoverer{Sysfs: sysfs, DevDir: dev, Vendor: "0x10de", Driver: "vfio-pci",
				Log: slog.New(slog.NewTextHandler(io.Discard, nil))}
			gs, err := d.Discover()
			if err != nil {
				t.Fatalf("Discover: %v", err)
			}
			if len(gs) != len(c.opt.bdfs) {
				t.Fatalf("discovered %d devices, want %d", len(gs), len(c.opt.bdfs))
			}
			healthy := 0
			for _, g := range gs {
				if g.Healthy {
					healthy++
				}
				t.Logf("bdf=%s group=%s healthy=%v reason=%q msix=%s", g.BDF, g.Group, g.Healthy, g.Reason, g.MSIXCheck)
				if c.wantReason != "" && !strings.Contains(g.Reason, c.wantReason) {
					t.Fatalf("reason=%q want substring %q", g.Reason, c.wantReason)
				}
				if c.wantHealthy > 0 && g.Reason != "" {
					t.Fatalf("healthy device must have empty reason, got %q", g.Reason)
				}
			}
			if healthy != c.wantHealthy {
				t.Fatalf("healthy=%d want %d", healthy, c.wantHealthy)
			}
		})
	}
}

// TestDeviceNodesAreStatOnly 静态守卫：设备节点只做 os.Stat 判类型，绝不 open。
// open 字符设备会真正占用设备（/dev/kvm 尤其），也会在无权限时产生误导性错误。
func TestDeviceNodesAreStatOnly(t *testing.T) {
	src, err := os.ReadFile("discover.go")
	if err != nil {
		t.Fatal(err)
	}
	s := string(src)
	if !strings.Contains(s, `os.Stat(filepath.Join(d.DevDir, "kvm"))`) {
		t.Fatal("kvm 节点必须用 os.Stat 判定")
	}
	if !strings.Contains(s, `os.Stat(node)`) {
		t.Fatal("vfio group 节点必须用 os.Stat 判定")
	}
	for _, bad := range []string{"os.Open(", "os.OpenFile(", `os.ReadFile(filepath.Join(d.DevDir`} {
		if strings.Contains(s, bad) {
			t.Fatalf("发现对设备节点的打开操作 %q：设备节点只允许 os.Stat", bad)
		}
	}
	t.Log("设备节点仅 os.Stat，未发现 open/ReadFile")
}
