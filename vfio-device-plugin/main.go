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

// vfio-dp：把已绑定 vfio-pci 的 GPU 广告为 Kubernetes 可调度资源（默认 vfio-dp/gpu），
// 并在 Allocate 时返回 /dev/kvm + /dev/vfio/<group> 的 DeviceSpec，
// 让 kubelet 放行 device cgroup —— 业务 Pod 因此可以用 privileged:false 跑 KVM 直通虚拟机。
//
// 安全边界：只读 sysfs，不做 bind/unbind；卡的绑定由启动时预绑或运维流程负责。
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/fsnotify/fsnotify"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

type config struct {
	Resource   string
	SockName   string
	PluginDir  string
	Sysfs      string
	DevRoot    string
	Vendor     string
	Driver     string
	WatchEvery time.Duration
	HealthAddr string
}

func env(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

// kubeletSock 与 PluginDir 保持一致：DEVICE_PLUGIN_PATH 被覆盖时，
// kubelet.sock 也应在同一目录，否则会出现「注册到旧目录、监听在新目录」的半失效状态。
func kubeletSock(cfg config) string {
	return filepath.Join(cfg.PluginDir, "kubelet.sock")
}

func loadConfig() config {
	c := config{
		Resource:   env("RESOURCE_NAME", "vfio-dp/gpu"),
		SockName:   env("SOCK_NAME", "vfio-dp.sock"),
		PluginDir:  env("DEVICE_PLUGIN_PATH", pluginapi.DevicePluginPath),
		Sysfs:      env("SYSFS_ROOT", "/sys"),
		DevRoot:    env("DEV_ROOT", "/dev"),
		Vendor:     env("GPU_VENDOR", "0x10de"),
		Driver:     env("VFIO_DRIVER", "vfio-pci"),
		HealthAddr: env("HEALTH_ADDR", ":8080"),
	}
	c.WatchEvery = 5 * time.Second
	if v := os.Getenv("WATCH_PERIOD_SECONDS"); v != "" {
		if d, err := time.ParseDuration(v + "s"); err == nil && d > 0 {
			c.WatchEvery = d
		}
	}
	if c.WatchEvery <= 0 {
		c.WatchEvery = 5 * time.Second
	}
	return c
}

var registerOK atomic.Bool

// errStopped 表示「收到退出信号而主动停止」，不是故障，进程应以 0 退出。
var errStopped = errors.New("stopped by signal")

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))
	slog.SetDefault(log)
	cfg := loadConfig()
	log.Info("vfio-dp starting", "resource", cfg.Resource, "socket", filepath.Join(cfg.PluginDir, cfg.SockName),
		"vendor", cfg.Vendor, "driver", cfg.Driver, "watchPeriod", cfg.WatchEvery.String())

	disc := &Discoverer{Sysfs: cfg.Sysfs, DevDir: cfg.DevRoot, Vendor: cfg.Vendor, Driver: cfg.Driver,
		RequireOK: true, Log: log}

	// 可观测：/healthz 供 livenessProbe；/devices 输出当前发现结果，便于排障。
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		if !registerOK.Load() {
			http.Error(w, "not registered with kubelet", http.StatusServiceUnavailable)
			return
		}
		fmt.Fprintln(w, "ok")
	})
	mux.HandleFunc("/devices", func(w http.ResponseWriter, r *http.Request) {
		gs, err := disc.Discover()
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(gs)
	})
	hs := &http.Server{Addr: cfg.HealthAddr, Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go func() {
		if err := hs.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Warn("health server stopped", "err", err)
		}
	}()

	stop := make(chan os.Signal, 2)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)

	// 把信号同时映射成 context 取消，让注册重试等阻塞点也能立刻响应 SIGTERM。
	sigCtx, sigCancel := context.WithCancel(context.Background())
	defer sigCancel()
	go func() {
		select {
		case s := <-stop:
			sigCancel()
			stop <- s // 回填，供 runOnce 的 select 走优雅关闭分支
		case <-sigCtx.Done():
		}
	}()

	exitCode := 0
	for {
		restart, err := runOnce(sigCtx, cfg, disc, log, stop)
		registerOK.Store(false)
		if err != nil {
			log.Error("plugin run ended with error", "err", err)
		}
		if !restart {
			log.Info("shutting down")
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			_ = hs.Shutdown(ctx)
			cancel()
			// 致命错误必须以非零码退出，否则 DaemonSet/liveness 会误以为正常结束。
			if err != nil && !errors.Is(err, errStopped) {
				exitCode = 1
			}
			log.Info("exiting", "exitCode", exitCode)
			os.Exit(exitCode)
		}
		log.Info("restarting plugin server (kubelet socket recreated)")
		select {
		case <-stop:
			log.Info("exiting", "exitCode", 0)
			return
		case <-time.After(time.Second):
		}
	}
}

// runOnce 起一轮 gRPC server + 注册 + 监听 kubelet.sock。
// 返回 restart=true 表示 kubelet 重启（socket 被重建），需要重新注册。
func runOnce(sigCtx context.Context, cfg config, disc *Discoverer, log *slog.Logger, stop <-chan os.Signal) (bool, error) {
	pollStop := make(chan struct{})
	defer close(pollStop)
	sockPath := filepath.Join(cfg.PluginDir, cfg.SockName)
	// DP 自身重启：先清理陈旧 socket，否则 listen 报 address already in use。
	if err := os.MkdirAll(cfg.PluginDir, 0o755); err != nil {
		return false, fmt.Errorf("mkdir plugin dir: %w", err)
	}
	if err := cleanupStaleSocket(sockPath, log); err != nil {
		return false, err
	}

	lis, err := net.Listen("unix", sockPath)
	if err != nil {
		return false, fmt.Errorf("listen %s: %w", sockPath, err)
	}
	defer func() {
		_ = lis.Close()
		_ = os.Remove(sockPath)
	}()

	srv := grpc.NewServer(grpc.UnaryInterceptor(unaryRecover(log)))
	pluginapi.RegisterDevicePluginServer(srv, newPluginServer(disc, log, cfg.WatchEvery))
	serveErr := make(chan error, 1)
	go func() {
		defer func() {
			if r := recover(); r != nil {
				serveErr <- fmt.Errorf("grpc serve panic: %v", r)
			}
		}()
		serveErr <- srv.Serve(lis)
	}()
	log.Info("grpc serving", "socket", sockPath)

	// 等自己的 socket 真正可用再注册，避免 kubelet 立刻回连失败。
	if err := waitSocket(sockPath, 10*time.Second); err != nil {
		srv.Stop()
		return false, err
	}

	regCtx, regCancel := context.WithTimeout(sigCtx, 3*time.Minute)
	err = register(regCtx, cfg, log)
	regCancel()
	if err != nil {
		srv.Stop()
		if sigCtx.Err() != nil {
			return false, errStopped
		}
		return false, err
	}
	registerOK.Store(true)

	// 监听 kubelet.sock 重建（kubelet 重启会删除并重建它）→ 触发重新注册。
	watcher, err := fsnotify.NewWatcher()
	restartCh := make(chan struct{}, 1)
	if err != nil {
		log.Warn("fsnotify unavailable, fall back to polling kubelet socket", "err", err)
		go pollKubelet(cfg, log, restartCh, pollStop)
	} else {
		defer watcher.Close()
		if err := watcher.Add(cfg.PluginDir); err != nil {
			log.Warn("watch plugin dir failed, fall back to polling", "err", err)
			go pollKubelet(cfg, log, restartCh, pollStop)
		} else {
			go func() {
				for {
					select {
					case ev, ok := <-watcher.Events:
						if !ok {
							return
						}
						if filepath.Base(ev.Name) == "kubelet.sock" &&
							(ev.Op&fsnotify.Create != 0 || ev.Op&fsnotify.Remove != 0) {
							log.Info("kubelet socket event", "op", ev.Op.String())
							select {
							case restartCh <- struct{}{}:
							default:
							}
						}
					case err, ok := <-watcher.Errors:
						if !ok {
							return
						}
						log.Warn("fsnotify error", "err", err)
					}
				}
			}()
		}
	}

	select {
	case <-stop:
		log.Info("signal received, graceful stop")
		stopped := make(chan struct{})
		go func() { srv.GracefulStop(); close(stopped) }()
		select {
		case <-stopped:
		case <-time.After(5 * time.Second):
			srv.Stop()
		}
		return false, nil
	case <-restartCh:
		srv.Stop()
		return true, nil
	case err := <-serveErr:
		return true, err
	}
}

func unaryRecover(log *slog.Logger) grpc.UnaryServerInterceptor {
	return func(ctx context.Context, req any, info *grpc.UnaryServerInfo, handler grpc.UnaryHandler) (resp any, err error) {
		defer func() {
			if r := recover(); r != nil {
				log.Error("rpc panic recovered", "method", info.FullMethod, "panic", r)
				err = fmt.Errorf("internal error in %s: %v", info.FullMethod, r)
			}
		}()
		return handler(ctx, req)
	}
}

// cleanupStaleSocket 只清理真正的 unix socket。
// 命中普通文件或目录说明该路径被别的东西占用，直接删会破坏无关数据，必须报错交由人处理。
func cleanupStaleSocket(sockPath string, log *slog.Logger) error {
	fi, err := os.Lstat(sockPath)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return fmt.Errorf("stat socket path %s: %w", sockPath, err)
	}
	if fi.Mode()&os.ModeSocket == 0 {
		return fmt.Errorf("path %s exists but is not a unix socket (mode=%s); refusing to remove it",
			sockPath, fi.Mode().String())
	}
	log.Info("removing stale socket", "path", sockPath, "mode", fi.Mode().String())
	if err := os.Remove(sockPath); err != nil {
		return fmt.Errorf("remove stale socket: %w", err)
	}
	return nil
}

func waitSocket(path string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		c, err := grpc.NewClient("unix://"+path, grpc.WithTransportCredentials(insecure.NewCredentials()))
		if err == nil {
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			_, err = pluginapi.NewDevicePluginClient(c).GetDevicePluginOptions(ctx, &pluginapi.Empty{})
			cancel()
			_ = c.Close()
			if err == nil {
				return nil
			}
		}
		time.Sleep(200 * time.Millisecond)
	}
	return fmt.Errorf("plugin socket %s not ready in %s", path, timeout)
}

func register(ctx context.Context, cfg config, log *slog.Logger) error {
	conn, err := grpc.NewClient("unix://"+kubeletSock(cfg), grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		return fmt.Errorf("dial kubelet: %w", err)
	}
	defer conn.Close()
	client := pluginapi.NewRegistrationClient(conn)
	backoff := time.Second
	for attempt := 1; ; attempt++ {
		rctx, cancel := context.WithTimeout(ctx, 10*time.Second)
		_, err := client.Register(rctx, &pluginapi.RegisterRequest{
			Version:      pluginapi.Version,
			Endpoint:     cfg.SockName,
			ResourceName: cfg.Resource,
			Options:      &pluginapi.DevicePluginOptions{GetPreferredAllocationAvailable: true},
		})
		cancel()
		if err == nil {
			log.Info("registered with kubelet", "resource", cfg.Resource, "endpoint", cfg.SockName, "attempt", attempt)
			return nil
		}
		log.Warn("register failed, will retry", "attempt", attempt, "err", err, "backoff", backoff.String())
		if ctx.Err() != nil {
			return fmt.Errorf("register deadline exceeded: %w", err)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(backoff):
		}
		if backoff < 15*time.Second {
			backoff *= 2
		}
	}
}

// pollKubelet：fsnotify 不可用时的兜底，靠 kubelet.sock 的 inode/ctime 变化判断重启。
func pollKubelet(cfg config, log *slog.Logger, restartCh chan<- struct{}, stop <-chan struct{}) {
	var last os.FileInfo
	for {
		select {
		case <-stop:
			return
		default:
		}
		fi, err := os.Stat(kubeletSock(cfg))
		if err == nil {
			// os.SameFile 比较设备号与 inode，跨平台可用；socket 被重建即视为 kubelet 重启。
			if last != nil && !os.SameFile(last, fi) {
				log.Info("kubelet socket changed (poll)")
				select {
				case restartCh <- struct{}{}:
				default:
				}
				return
			}
			last = fi
		}
		select {
		case <-stop:
			return
		case <-time.After(3 * time.Second):
		}
	}
}
