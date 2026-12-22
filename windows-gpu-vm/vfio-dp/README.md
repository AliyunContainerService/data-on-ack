# vfio-dp：GPU 直通设备插件

把已绑定 `vfio-pci` 的 NVIDIA GPU 上报为 Kubernetes 可调度资源（默认 `vfio-dp/gpu`），
并在 `Allocate` 时返回 `/dev/kvm`、`/dev/vfio/vfio` 与每张卡的 `/dev/vfio/<group>`，
让 kubelet 放行 device cgroup。业务 Pod 因此可以用 `privileged: false` 运行 KVM 直通虚拟机。

## 安全边界

- **只读 sysfs**，绝不自行 `bind`/`unbind`。卡的绑定由开机预绑或运维流程负责。
- 不执行外部输入，不拼接 shell 命令。
- 出厂部署 `privileged: false` + `allowPrivilegeEscalation: false` + `readOnlyRootFilesystem: true`
  + `capabilities: {drop: ["ALL"], add: ["SYS_ADMIN"]}`。**仍不是特权容器**；
  `SYS_ADMIN` 仅用于读取完整 PCI 配置空间做 MSI-X PBA 校验，不做任何 bind/unbind。

## 健康门禁与能力自适应（重要）

插件在把一张卡标成 `Healthy` 之前依次检查：

1. 驱动为 `vfio-pci`，vendor/class 匹配。
2. IOMMU group 存在且 viable（组内其他设备必须无驱动或同样绑 vfio-pci/pci-stub）。
3. `/dev/vfio/<group>` 与 `/dev/kvm` 设备节点存在。
4. **BAR 地址门禁**：读 sysfs 的 `resource`，已实现的内存 BAR（`IORESOURCE_MEM`）地址不得为 0。
   这一项**在任何权限下都生效**，不需要 capability。
5. **MSI-X PBA 校验（能力自适应）**：读 `config` 走 capability 链表，确认 PBA 引用的 BAR 已分配，
   且 `offset + 8` 不超过该 BAR 大小。

关于第 5 项的权限事实：Linux 对**没有 `CAP_SYS_ADMIN`** 的进程只返回 PCI 配置空间的前 **64 字节**，
无法遍历 capability 链表。因此：

| 部署权限 | 第 4 项 BAR 地址门禁 | 第 5 项 MSI-X 校验 | 后果 |
| --- | --- | --- | --- |
| **出厂默认**：`drop:[ALL]` + `add:["SYS_ADMIN"]`（仍非特权） | 生效 | **生效** | 门禁完整，`/devices` 里 `msixCheck=done`；ReBAR 掉档导致 PBA 越界的坏卡会被标 Unhealthy，不会分给业务 |
| 自行去掉 `SYS_ADMIN`（只剩 `drop:[ALL]`） | 生效 | **跳过** | 内核只给 64 字节配置空间，插件打一条一次性 `Warn`，`msixCheck=skipped-truncated-config`；**「BAR 地址非 0 但 ReBAR 掉档导致 PBA 越界」这类坏卡会被判成健康**，可能出现「插件说健康、虚拟机起不来」 |

为什么默认授予：本项目真实遇到过的故障形态正是「掉链重枚举后 Resizable BAR 掉回最小档」，
这类卡的 BAR 起始地址非 0，只有 MSI-X PBA 校验能识别。去掉该能力等于放弃对这一类坏卡的检测，请自行权衡。

两种配置片段：

```yaml
# 出厂默认：门禁完整（推荐）
securityContext:
  privileged: false
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities: {drop: ["ALL"], add: ["SYS_ADMIN"]}
```

```yaml
# 收紧权限：只剩 BAR 地址校验，ReBAR 掉档类坏卡会被判健康
securityContext:
  privileged: false
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities: {drop: ["ALL"]}
```

代码是**能力自适应**的：两种配置都能正常运行，不会静默假装校验过——
跳过时既有 `Warn` 日志，也有 `/devices` 的 `msixCheck` 字段可查。

两条 Unhealthy 文案与代码分支一一对应，**不混用**：

| 分支条件 | 文案 |
| --- | --- |
| PBA 引用的 BAR 大小为 0（未分配） | `MSI-X PBA in BAR%d but that BAR is unassigned` |
| BAR 大小 > 0 但 `offset+8` 越界 | `MSI-X PBA offset 0x%x outside BAR%d (size 0x%x)` |

单元测试 `TestBarHealthTwoUnhealthyMessagesNotMixed` 锁定了这两条文案。

## 构建与测试

```bash
go build ./...                     # 不需要 GOFLAGS，go.mod/go.sum 已锁定完整依赖
go vet ./...
go test -race -count=1 ./...
make build                         # bin/vfio-dp
make test
make image IMG=<REGISTRY>/vfio-dp TAG=v2.1.0
make push  IMG=<REGISTRY>/vfio-dp TAG=v2.1.0
```

Dockerfile 为多阶段构建，`COPY go.mod go.sum` 后按 `-mod=readonly` 构建；
`GOPROXY`、builder 与 runtime 基础镜像都可以用 `--build-arg` 覆盖。

## 环境变量

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `RESOURCE_NAME` | `vfio-dp/gpu` | 上报的资源名。不要与 `nvidia.com/gpu` 同名 |
| `SOCK_NAME` | `vfio-dp.sock` | 插件 unix socket 文件名 |
| `DEVICE_PLUGIN_PATH` | `/var/lib/kubelet/device-plugins/` | 插件目录；`kubelet.sock` 也按该目录解析 |
| `SYSFS_ROOT` / `DEV_ROOT` | `/sys` / `/dev` | 便于测试与容器内挂载 |
| `GPU_VENDOR` | `0x10de` | GPU 厂商 ID |
| `VFIO_DRIVER` | `vfio-pci` | 只广告绑定到该驱动的卡 |
| `WATCH_PERIOD_SECONDS` | `5` | 设备变化轮询周期；非正数回落到 5 秒 |
| `HEALTH_ADDR` | `:8080` | `/healthz` 与 `/devices` 监听地址 |

## 可观测

- `/healthz`：注册成功返回 200，供 liveness/readiness 使用。
- `/devices`：JSON 输出每张卡的 BDF、group、驱动、组成员、`groupViable`、`groupNodeExists`、
  `barHealthy`、`msixCheck`、`healthy` 与不健康原因。
- 结构化 JSON 日志：发现、注册、分配、设备变化、异常与降级都有记录。

## 鲁棒性

- kubelet 重启：fsnotify 监听 `kubelet.sock` 重建后自动重新注册；fsnotify 不可用时回落轮询（可被停止，无 goroutine 泄漏）。
- 插件自身重启：先清理陈旧 socket 再监听。
- 注册失败退避重试；unary 与流式 RPC 均有 recover；SIGTERM 优雅退出并删除 socket。
- 多卡 `Allocate` 原子校验：任一卡不可用则整体失败，并指明是哪张卡、什么原因。
