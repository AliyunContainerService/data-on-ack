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
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// writeFixture 造一个最小 sysfs 设备目录：resource + config。
func writeFixture(t *testing.T, bars [][2]uint64, msixPBA *uint32, cfgLen int) string {
	t.Helper()
	root := t.TempDir()
	base := filepath.Join(root, "bus/pci/devices/0000:01:00.0")
	if err := os.MkdirAll(base, 0o755); err != nil {
		t.Fatal(err)
	}
	var sb strings.Builder
	for i := 0; i < 7; i++ {
		if i < len(bars) {
			fmt.Fprintf(&sb, "0x%016x 0x%016x 0x%016x\n", bars[i][0], bars[i][1], 0x14220c)
		} else {
			sb.WriteString("0x0000000000000000 0x0000000000000000 0x0000000000000000\n")
		}
	}
	if err := os.WriteFile(filepath.Join(base, "resource"), []byte(sb.String()), 0o644); err != nil {
		t.Fatal(err)
	}
	cfg := make([]byte, cfgLen)
	if cfgLen >= 64 {
		binary.LittleEndian.PutUint16(cfg[0x06:], 0x10) // capabilities list present
		cfg[0x34] = 0x40                                // cap pointer
	}
	if msixPBA != nil && cfgLen >= 0x40+12 {
		cfg[0x40] = 0x11 // MSI-X capability ID
		cfg[0x41] = 0x00 // next pointer
		binary.LittleEndian.PutUint32(cfg[0x40+8:], *msixPBA)
	}
	if err := os.WriteFile(filepath.Join(base, "config"), cfg, 0o644); err != nil {
		t.Fatal(err)
	}
	return root
}

func TestBarHealth(t *testing.T) {
	const bar0Size = 64 << 20     // 64 MiB
	pbaIn := uint32(0x00ba0000)   // BAR0, offset 0xba0000（在 64MiB 内）
	pbaOut := uint32(0x04100000)  // BAR0, offset 0x4100000 = 65MiB（超出 64MiB）
	pbaBAR2 := uint32(0x00000002) // BAR2, offset 0
	cases := []struct {
		name    string
		bars    [][2]uint64
		pba     *uint32
		cfgLen  int
		wantOK  bool
		wantSub string
	}{
		{
			name:   "healthy: BAR 已分配且 PBA 在范围内",
			bars:   [][2]uint64{{0x26000000000, 0x26000000000 + bar0Size - 1}},
			pba:    &pbaIn,
			cfgLen: 256,
			wantOK: true,
		},
		{
			name:    "BAR 已实现但地址为 0",
			bars:    [][2]uint64{{0, bar0Size - 1}},
			pba:     &pbaIn,
			cfgLen:  256,
			wantOK:  false,
			wantSub: "address is 0",
		},
		{
			name:    "PBA 引用的 BAR 未分配",
			bars:    [][2]uint64{{0x26000000000, 0x26000000000 + bar0Size - 1}},
			pba:     &pbaBAR2,
			cfgLen:  256,
			wantOK:  false,
			wantSub: "but that BAR is unassigned",
		},
		{
			name:    "PBA 偏移超出 BAR 大小",
			bars:    [][2]uint64{{0x26000000000, 0x26000000000 + bar0Size - 1}},
			pba:     &pbaOut,
			cfgLen:  256,
			wantOK:  false,
			wantSub: "outside BAR0",
		},
		{
			name:   "无 CAP_SYS_ADMIN 时只能读到 64 字节：跳过 MSI-X 校验",
			bars:   [][2]uint64{{0x26000000000, 0x26000000000 + bar0Size - 1}},
			pba:    &pbaOut,
			cfgLen: 64,
			wantOK: true,
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			root := writeFixture(t, c.bars, c.pba, c.cfgLen)
			d := &Discoverer{Sysfs: root, DevDir: filepath.Join(root, "dev"), Vendor: "0x10de", Driver: "vfio-pci"}
			ok, reason, state := d.barHealth("0000:01:00.0")
			if ok != c.wantOK {
				t.Fatalf("barHealth ok=%v want %v (reason=%q)", ok, c.wantOK, reason)
			}
			if c.wantSub != "" && !strings.Contains(reason, c.wantSub) {
				t.Fatalf("reason=%q want substring %q", reason, c.wantSub)
			}
			if c.cfgLen < 66 && state != "skipped-truncated-config" {
				t.Fatalf("truncated config must be reported as skipped, got %q", state)
			}
			t.Logf("barHealth ok=%v reason=%q msix=%s", ok, reason, state)
		})
	}
}

// TestBarAddressGateUnifiedWithShell 锁定与 shell 侧一致的判据：
// **flags≠0 且 start==0 即坏**，不看 end；flags==0 的占位行忽略。
func TestBarAddressGateUnifiedWithShell(t *testing.T) {
	cases := []struct {
		name   string
		line0  string
		wantOK bool
	}{
		{
			name:   "flags≠0 且 start=end=0（此前漏判的分支）",
			line0:  "0x0000000000000000 0x0000000000000000 0x000000000014220c",
			wantOK: false,
		},
		{
			name:   "flags≠0 且 start=0、end≠0",
			line0:  "0x0000000000000000 0x0000000003ffffff 0x000000000014220c",
			wantOK: false,
		},
		{
			name:   "I/O BAR（flags=0x100）start=0 也判坏，与 shell 一致",
			line0:  "0x0000000000000000 0x00000000000000ff 0x0000000000000100",
			wantOK: false,
		},
		{
			name:   "flags==0 的占位行忽略",
			line0:  "0x0000000000000000 0x0000000000000000 0x0000000000000000",
			wantOK: true,
		},
		{
			name:   "已分配的内存 BAR 通过",
			line0:  "0x0000026000000000 0x0000026003ffffff 0x000000000014220c",
			wantOK: true,
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			root := t.TempDir()
			base := filepath.Join(root, "bus/pci/devices/0000:01:00.0")
			if err := os.MkdirAll(base, 0o755); err != nil {
				t.Fatal(err)
			}
			res := c.line0 + "\n"
			for i := 1; i < 7; i++ {
				res += "0x0000000000000000 0x0000000000000000 0x0000000000000000\n"
			}
			if err := os.WriteFile(filepath.Join(base, "resource"), []byte(res), 0o644); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(base, "config"), make([]byte, 64), 0o644); err != nil {
				t.Fatal(err)
			}
			d := &Discoverer{Sysfs: root, DevDir: filepath.Join(root, "dev")}
			ok, reason, state := d.barHealth("0000:01:00.0")
			if ok != c.wantOK {
				t.Fatalf("ok=%v want %v reason=%q", ok, c.wantOK, reason)
			}
			if !ok && !strings.Contains(reason, "address is 0") {
				t.Fatalf("unexpected reason %q", reason)
			}
			t.Logf("gate ok=%v reason=%q msix=%s", ok, reason, state)
		})
	}
}

// TestBarHealthTwoUnhealthyMessagesNotMixed 锁定两条文案与分支的对应关系，防止混用。
func TestBarHealthTwoUnhealthyMessagesNotMixed(t *testing.T) {
	// size==0：只实现 BAR0，PBA 却指向 BAR2（该 BAR flags==0，地址门禁不介入，交由 MSI-X 分支判定）
	root := writeFixture(t, [][2]uint64{{0x26000000000, 0x26003ffffff}},
		func() *uint32 { v := uint32(2); return &v }(), 256)
	d := &Discoverer{Sysfs: root}
	ok, reason, _ := d.barHealth("0000:01:00.0")
	if ok || reason != "MSI-X PBA in BAR2 but that BAR is unassigned" {
		t.Fatalf("size==0 branch message mismatch: ok=%v reason=%q", ok, reason)
	}
	// size>0 且越界
	root2 := writeFixture(t, [][2]uint64{{0x26000000000, 0x26003ffffff}},
		func() *uint32 { v := uint32(0x04100000); return &v }(), 256)
	d2 := &Discoverer{Sysfs: root2}
	ok2, reason2, _ := d2.barHealth("0000:01:00.0")
	if ok2 || reason2 != "MSI-X PBA offset 0x4100000 outside BAR0 (size 0x4000000)" {
		t.Fatalf("out-of-range branch message mismatch: ok=%v reason=%q", ok2, reason2)
	}
	t.Logf("unassigned=%q", reason)
	t.Logf("out-of-range=%q", reason2)
}

func TestSignatureChangesWithHealth(t *testing.T) {
	a := []GPU{{BDF: "0000:01:00.0", Group: "10", Healthy: true}}
	b := []GPU{{BDF: "0000:01:00.0", Group: "10", Healthy: false, Reason: "BAR unhealthy: x"}}
	if signature(a) == signature(b) {
		t.Fatal("signature must change when health flips")
	}
}
