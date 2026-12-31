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
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func discardLog() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

// TestCleanupStaleSocket 覆盖：不存在 / 真 socket / 普通文件 / 目录 四种情形。
func TestCleanupStaleSocket(t *testing.T) {
	t.Run("不存在时直接通过", func(t *testing.T) {
		p := filepath.Join(t.TempDir(), "absent.sock")
		if err := cleanupStaleSocket(p, discardLog()); err != nil {
			t.Fatalf("absent path must be ok: %v", err)
		}
	})
	t.Run("真 unix socket 被清理", func(t *testing.T) {
		// unix socket 路径长度有上限，用短目录避免 macOS 下 bind: invalid argument
		dir, err := os.MkdirTemp("", "dp")
		if err != nil {
			t.Fatal(err)
		}
		defer os.RemoveAll(dir)
		p := filepath.Join(dir, "s.sock")
		l, err := net.Listen("unix", p)
		if err != nil {
			t.Fatal(err)
		}
		defer l.Close()
		if err := cleanupStaleSocket(p, discardLog()); err != nil {
			t.Fatalf("stale socket cleanup: %v", err)
		}
		if _, err := os.Lstat(p); !os.IsNotExist(err) {
			t.Fatal("socket should have been removed")
		}
	})
	t.Run("普通文件拒绝删除", func(t *testing.T) {
		p := filepath.Join(t.TempDir(), "not-a-socket")
		if err := os.WriteFile(p, []byte("important"), 0o644); err != nil {
			t.Fatal(err)
		}
		err := cleanupStaleSocket(p, discardLog())
		if err == nil {
			t.Fatal("regular file must be refused")
		}
		if _, statErr := os.Lstat(p); statErr != nil {
			t.Fatal("regular file must NOT be deleted")
		}
		t.Logf("refused: %v", err)
	})
	t.Run("目录拒绝删除", func(t *testing.T) {
		p := t.TempDir()
		err := cleanupStaleSocket(p, discardLog())
		if err == nil {
			t.Fatal("directory must be refused")
		}
		if _, statErr := os.Lstat(p); statErr != nil {
			t.Fatal("directory must NOT be deleted")
		}
		t.Logf("refused: %v", err)
	})
}

// TestRegisterReturnsOnContextCancel 确认注册重试会响应取消（SIGTERM 映射为 ctx 取消），
// 不会在 backoff 里干等到 DaemonSet grace 期满被 SIGKILL。
func TestRegisterReturnsOnContextCancel(t *testing.T) {
	cfg := loadConfig()
	cfg.PluginDir = t.TempDir() // 该目录下没有 kubelet.sock，注册必然失败并进入重试
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- register(ctx, cfg, discardLog()) }()
	time.Sleep(150 * time.Millisecond)
	cancel()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("register must return an error when cancelled")
		}
		t.Logf("register returned promptly: %v", err)
	case <-time.After(3 * time.Second):
		t.Fatal("register did not return within 3s after cancel")
	}
}

// TestLoadConfigWatchPeriodFallback 确认非正数/非法取值回落到 5s，避免 NewTicker panic。
func TestLoadConfigWatchPeriodFallback(t *testing.T) {
	for _, v := range []string{"0", "-3", "abc", ""} {
		t.Setenv("WATCH_PERIOD_SECONDS", v)
		if got := loadConfig().WatchEvery; got != 5*time.Second {
			t.Fatalf("WATCH_PERIOD_SECONDS=%q → %v, want 5s", v, got)
		}
	}
	t.Setenv("WATCH_PERIOD_SECONDS", "2")
	if got := loadConfig().WatchEvery; got != 2*time.Second {
		t.Fatalf("valid value ignored: %v", got)
	}
}

// TestKubeletSockFollowsPluginDir 确认 DEVICE_PLUGIN_PATH 覆盖后 kubelet.sock 同目录解析。
func TestKubeletSockFollowsPluginDir(t *testing.T) {
	t.Setenv("DEVICE_PLUGIN_PATH", "/custom/dp/")
	cfg := loadConfig()
	if got := kubeletSock(cfg); got != "/custom/dp/kubelet.sock" {
		t.Fatalf("kubeletSock=%q", got)
	}
}
