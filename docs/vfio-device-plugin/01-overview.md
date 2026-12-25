---
sidebar_position: 1
title: 概述与部署
---

## 概述与部署

`vfio-dp` 是一个 Kubernetes 设备插件（device plugin），把已经绑定到 `vfio-pci` 驱动的 NVIDIA GPU
上报为可调度资源（默认资源名 `vfio-dp/gpu`），并在分配时把直通所需的设备节点交给容器，
让业务 Pod 用 **`privileged: false`** 就能独占整张 GPU 运行 KVM 直通虚拟机。

本组件只负责「发现卡、上报资源、分配时放行设备」，**不做任何驱动绑定/解绑**。
卡的绑定由您的开机预绑或运维流程负责（见下方「前提条件」）。

### 您可以得到什么

- 业务 Pod 通过 `resources.limits["vfio-dp/gpu"]` 申请整张直通卡，调度器按资源数量调度。
- 分配时自动拿到 `/dev/kvm`、`/dev/vfio/vfio` 与每张卡的 `/dev/vfio/<group>`，kubelet 放行 device cgroup。
- 无需特权容器：出厂部署 `privileged: false`，仅按健康校验需要授予最小能力。
- 多卡原子分配：申请 N 张卡时，任一张不可用则整体失败并指明原因，不会「拿到一半卡」。
- 与 ACK 原生 GPU 设备插件用不同资源名、不同节点标签，便于在「全直通」与「全容器计算」两种**互斥**模式间切换。

### 适用与不适用

- 适用：需要在 ACK **裸金属** GPU 节点上，把整张 GPU 直通给非特权 Pod 里的 KVM 虚拟机。
- 不适用：普通虚拟化 GPU 实例（无 IOMMU 与设备独占条件）；只需 Linux 容器内 GPU 计算（直接用 `nvidia.com/gpu`）；
  需要 vGPU 切分（本插件是整卡直通，不做切分）。

**图 1：资源上报与 Allocate 注入。** 这张图说明插件如何把卡上报给 kubelet，以及 Pod 申请卡时拿到哪些设备与变量。

```mermaid
sequenceDiagram
  autonumber
  participant D as vfio-dp 插件
  participant K as kubelet
  participant S as 调度器
  participant P as 业务 Pod（非特权）
  D->>D: 只读 sysfs 发现已绑 vfio-pci 的卡<br/>逐级健康判定，坏卡标 Unhealthy
  D->>K: 注册并上报资源 vfio-dp/gpu<br/>ListAndWatch 推送 Healthy/Unhealthy
  S->>K: Pod 申请 N 张 vfio-dp/gpu
  K->>D: Allocate（指定 N 张卡）
  Note over D: 多卡原子校验<br/>任一卡不可用则整体失败
  D-->>K: DeviceSpec：/dev/kvm、/dev/vfio/vfio、/dev/vfio/组号 ×N
  D-->>K: 环境变量：GPU_BDF、VFIO_GPU_BDF、VFIO_GROUPS、GPU_COUNT<br/>NVIDIA_VISIBLE_DEVICES=void
  K->>P: 据 DeviceSpec 放行 device cgroup，启动容器
  P->>P: 容器内可见设备节点，无需 privileged
```

## 前提条件

以下条件缺一不可，否则插件不会把卡上报为可用，或 Pod 拿到卡也无法直通。
本插件**只读 sysfs 做判断**，不会替您完成绑定，请在部署前自行确认。

| 条件 | 为什么需要 | 怎么判断 |
| --- | --- | --- |
| 裸金属节点 | 直通依赖 IOMMU 与设备独占，普通虚拟化实例不具备 | ECS 实例规格为 `ebm` 系列 |
| IOMMU 已开启 | 没有 IOMMU 就没有隔离的 device group，无法安全直通 | 节点上 `ls /sys/kernel/iommu_groups` 有内容；`dmesg \| grep -i -E 'DMAR\|AMD-Vi'` 有启用记录 |
| **全部 GPU** 已绑 `vfio-pci` | 本方案不支持混合部署：一个节点要么全部直通、要么全部容器计算 | `lspci -Dnnk -s <BDF>` 的 `Kernel driver in use: vfio-pci` |
| 每张卡独占一个 IOMMU group | 组内有其他设备时须一起处理，否则 group 不可用 | `ls /sys/bus/pci/devices/<BDF>/iommu_group/devices/` 只有目标卡 |
| 开机预绑**全部卡**（早于 NVIDIA 驱动加载） | 监控/巡检类常驻进程会先持有 NVIDIA 设备节点，运行时再解绑会阻塞；只绑部分卡会形成不支持的混合形态 | 重启后 `lspci` 目标卡仍是 `vfio-pci`，且 `nvidia-smi` 看不到这些卡 |
| `/dev/kvm` 可用 | KVM 不可用时直通没有意义 | 节点上 `ls -l /dev/kvm` 存在且是字符设备 |

> **说明**
> 「开机预绑」指在 NVIDIA 驱动加载之前，用 `driver_override` 把**节点上全部 GPU**交给 `vfio-pci`，
> 并阻止 udev 抢先加载 NVIDIA 驱动。具体预绑实现由您的节点初始化流程负责，本组件不再随仓提供预绑脚本。
> 判断预绑是否成功：重启后目标卡 `Kernel driver in use: vfio-pci`、`/dev/vfio/` 下出现对应 group 节点。

> **警告**
> 不要在卡仍被进程持有时强行解绑 NVIDIA 驱动。解绑会阻塞在内核等待引用计数归零，可能把卡拖入半移除态。
> 共享节点请改用开机预绑，让监控类进程从一开始就拿不到这些卡。

## 部署

### 步骤一：构建并推送镜像（必做）

**目的**：插件以 DaemonSet 运行，需要您自己的镜像仓库地址。

**前置**：已 clone 仓库并进入组件目录 `vfio-device-plugin/`；有可用的容器镜像仓库。

**操作**：

```bash
cd vfio-device-plugin
make image IMG=<REGISTRY>/<NAMESPACE>/vfio-dp TAG=v2.1.0
make push  IMG=<REGISTRY>/<NAMESPACE>/vfio-dp TAG=v2.1.0
```

也可以直接用 Dockerfile 构建（多阶段构建，`COPY go.mod go.sum` 后按 `-mod=readonly` 锁定依赖）：

```bash
docker build -t <REGISTRY>/<NAMESPACE>/vfio-dp:v2.1.0 .
```

无法直连 Docker Hub / Go 模块代理时，用 `--build-arg` 覆盖 `GO_BUILDER_IMAGE`、`RUNTIME_IMAGE`、`GOPROXY`。

**预期结果**：镜像推送成功，仓库里可见 `vfio-dp:v2.1.0`。

**失败怎么办**：构建报依赖缺失时确认 `go.mod`/`go.sum` 完整（本组件已锁定，无需 `go mod tidy`）；
网络受限就用上面的 `--build-arg` 换镜像源与代理。

### 步骤二：给已预绑的节点打标签（必做）

**目的**：插件只调度到带 `vfio-dp=enabled` 标签的节点，避免跑到未预绑的节点上。

**前置**：目标节点已完成开机预绑（见「前提条件」）。

**操作**：

```bash
kubectl label node <NODE_NAME> vfio-dp=enabled --overwrite
```

**预期结果**：`node/<NODE_NAME> labeled`。

**失败怎么办**：标签打错节点会让插件调度到未预绑节点，上报 0 张卡；用 `kubectl get node <NODE_NAME> --show-labels` 核对。

### 步骤三：部署 DaemonSet（必做）

**目的**：在每个已预绑节点上运行插件，向 kubelet 注册并上报资源。

**前置**：步骤一、二完成。

**操作**：把 `manifests/vfio-dp-daemonset.yaml` 中的 `<NAMESPACE>`、`<REGISTRY>`、`<PULL_SECRET>` 换成您的值后应用
（公开镜像可删除 `imagePullSecrets` 一行）：

```bash
kubectl -n <NAMESPACE> apply -f manifests/vfio-dp-daemonset.yaml
```

关键参数：

| 项 | 含义 | 取值建议 | 改错的后果 |
| --- | --- | --- | --- |
| 节点标签 `vfio-dp=enabled` | 插件的 nodeSelector | 与步骤二一致 | 不一致则插件不调度到该节点 |
| `RESOURCE_NAME` | 上报的资源名 | 默认 `vfio-dp/gpu` | 与 `nvidia.com/gpu` 同名会互相覆盖 |
| `WATCH_PERIOD_SECONDS` | 设备变化轮询周期 | 默认 5 秒 | 调大则设备变化发现变慢；非正数回落 5 秒 |
| `capabilities` | 权限 | 出厂 `drop: ALL` + `add: SYS_ADMIN`（仍非特权） | 去掉 `SYS_ADMIN` 则 MSI-X 校验跳过，见「健康门禁与常见问题」 |

**预期结果**：插件 Pod Running，日志出现注册与发现记录：

```
{"msg":"registered with kubelet","resource":"vfio-dp/gpu","endpoint":"vfio-dp.sock","attempt":1}
{"msg":"listandwatch initial","count":4,"devices":"0000:96:00.0/grp68/Healthy 0000:d7:00.0/grp39/Healthy 0000:ed:00.0/grp10/Healthy 0001:04:00.0/grp295/Healthy"}
```

（上面是参考环境的实测日志，卡数与 BDF/组号随您的节点变化；组号也会跨重启变化，不要写死。）

**失败怎么办**：Pod 不运行先查 nodeSelector 与镜像拉取；注册失败通常是 `/var/lib/kubelet/device-plugins` 未正确挂载；
资源数为 0 而卡已预绑，用 `/devices` 端点看每张卡的判定原因（见「健康门禁与常见问题」）。

### 步骤四：确认资源已上报（必做）

**目的**：验证调度器能看到可直通卡数。

**前置**：步骤三完成。

**操作**：

```bash
# allocatable 才是「现在能分出去几张」；capacity 含被判 Unhealthy 的卡，只看它会掩盖问题
kubectl get node <NODE_NAME> -o jsonpath='{.status.allocatable.vfio-dp\/gpu}{"\n"}'
# 两个数一起看，差值就是被判不健康的卡数
kubectl get node <NODE_NAME> -o jsonpath='{.status.capacity.vfio-dp\/gpu}{" / "}{.status.allocatable.vfio-dp\/gpu}{"\n"}'
```

**预期结果**：`allocatable` 等于预绑且健康的卡数（参考环境实测为 `4`，与 `capacity` 相同）。
资源名是 `vfio-dp/gpu`，jsonpath 里把 `/` 转义为 `\/`；写成 `vfio-dp\.com/gpu` 会得到空输出，
那是资源名写错，不是插件没上报。

**失败怎么办**：输出为空先核对资源名与节点标签；`allocatable` 小于 `capacity`，
说明有卡被判 Unhealthy，用 `/devices` 看是哪张、什么原因（常见是 IOMMU group 不 viable、
设备节点缺失、BAR 未分配）。若 `allocatable` 为 `0` 而卡看起来正常，先确认 DaemonSet 是否挂了宿主 `/dev/kvm`。

> **说明**
> DaemonSet 以 `hostPath` + `type: CharDevice` 只读挂载宿主 `/dev/kvm`（插件只 `os.Stat`，不打开它）。
> 没有该设备的节点会在挂载阶段就失败、Pod 起不来；即使设法让它起来，健康门禁也会把该节点全部卡判为
> `Unhealthy`（`allocatable=0`）。两种表现都说明**这个节点不具备直通条件**，不是插件故障。

## 安全边界

- **只读 sysfs**，绝不自行 `bind`/`unbind`；不执行外部输入，不拼接 shell 命令。
- 出厂 `privileged: false` + `allowPrivilegeEscalation: false` + `readOnlyRootFilesystem: true`
  + `capabilities: {drop: ["ALL"], add: ["SYS_ADMIN"]}`，**仍不是特权容器**。
  `SYS_ADMIN` 仅用于读取完整 PCI 配置空间做 MSI-X PBA 校验，取舍见「健康门禁与常见问题」。

## 环境变量

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `RESOURCE_NAME` | `vfio-dp/gpu` | 上报的资源名，不要与 `nvidia.com/gpu` 同名 |
| `SOCK_NAME` | `vfio-dp.sock` | 插件 unix socket 文件名 |
| `DEVICE_PLUGIN_PATH` | `/var/lib/kubelet/device-plugins/` | 插件目录，`kubelet.sock` 也按该目录解析 |
| `SYSFS_ROOT` / `DEV_ROOT` | `/sys` / `/dev` | 便于测试与容器内挂载 |
| `GPU_VENDOR` | `0x10de` | GPU 厂商 ID |
| `VFIO_DRIVER` | `vfio-pci` | 只广告绑定到该驱动的卡 |
| `WATCH_PERIOD_SECONDS` | `5` | 设备变化轮询周期，非正数回落 5 秒 |
| `HEALTH_ADDR` | `:8080` | `/healthz` 与 `/devices` 监听地址 |
