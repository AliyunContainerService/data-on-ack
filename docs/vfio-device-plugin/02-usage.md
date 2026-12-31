---
sidebar_position: 2
title: 使用与调度模式切换
---

## 使用与调度模式切换

本页说明业务 Pod 如何申请直通卡、分配时注入了什么，以及节点在「全直通」与「全容器计算」两种互斥模式之间如何切换。

## 申请直通卡

在 Pod 的 `resources` 里写 `vfio-dp/gpu` 即可，申请几张写几：

```yaml
resources:
  limits:
    vfio-dp/gpu: 1     # 多卡写 2 或更多
  requests:
    vfio-dp/gpu: 1
```

调度器按节点上报的 `vfio-dp/gpu` 数量调度。节点标签需为 `vfio-dp=enabled`（插件只在这类节点运行）。

### Allocate 注入了什么

分配成功时，插件返回设备节点（`DeviceSpec`，kubelet 据此放行 device cgroup）与环境变量：

| 类别 | 内容 | 说明 |
| --- | --- | --- |
| 设备节点 | `/dev/kvm`、`/dev/vfio/vfio` | 共享设备，每个容器只返回一次 |
| 设备节点 | `/dev/vfio/<group>` ×N | 每张分到的卡对应一个 IOMMU group 节点 |
| 环境变量 | `GPU_BDF`、`VFIO_GPU_BDF` | 分到的卡 PCI 地址，多卡用逗号分隔（两者同值） |
| 环境变量 | `VFIO_GROUPS` | 对应的 IOMMU group 号，逗号分隔 |
| 环境变量 | `GPU_COUNT` | 分到的卡数 |
| 环境变量 | `NVIDIA_VISIBLE_DEVICES=void` | 关闭 NVIDIA 容器运行时的自动注入，避免与本插件的设备放行冲突 |

> **说明**
> `NVIDIA_VISIBLE_DEVICES` 被固定置为 `void`，**不是**把 group 号填进去。节点默认运行时若是
> nvidia-container-runtime，填 BDF 会让它去 NVML 找卡而报 `unknown device`（vfio 卡对 NVML 不可见）；
> 置 `void` 关闭其注入，改由本插件的 `DeviceSpec` 放行设备。

> **警告**
> 用 hostPath 把 `/dev/kvm`、`/dev/vfio` 挂进容器只是让它「可见」，**不等于** device cgroup 放行。
> 必须由本插件在 Allocate 返回 `DeviceSpec`，kubelet 才会添加放行规则。这也是用插件而非 hostPath 的原因。

### 多卡原子分配

申请多张卡时，`Allocate` 做**原子校验**：任一张卡不可用（Unhealthy、被并发占用、ID 未知）则**整体失败**，
并指明是哪张卡、什么原因，不会出现「拿到一半卡」。同一张卡不会被两个容器同时拿到（并发窗口内去重）。

**失败怎么办**：分配失败看插件日志的 `allocate` 记录与 `/devices` 的卡状态；
资源不足则 Pod Pending，用 `kubectl describe pod` 看事件里的资源不足提示。

## 最小示例

仓库提供 `examples/pod-request-gpu.yaml`：申请 1 张直通卡，验证设备节点与环境变量到位，**不是虚拟机负载**。
换成您自己的 KVM/虚拟机镜像时，只需替换 `image` 与 `command`，资源与设备写法不变。

**目的**：确认「资源能申请到、设备节点到位、Pod 无需特权」。

**前置**：概述页部署完成，节点已上报 `vfio-dp/gpu`。

**操作**：把 `<NAMESPACE>`、`<YOUR_IMAGE>` 换成您的值（任意带 shell 的镜像即可，例如 `alpine:3.20`）后应用：

```bash
kubectl -n <NAMESPACE> apply -f examples/pod-request-gpu.yaml
kubectl -n <NAMESPACE> logs vfio-dp-smoke
```

示例逐行说明：

| 片段 | 作用 |
| --- | --- |
| `nodeSelector: {vfio-dp: enabled}` | 调度到已预绑节点 |
| `resources.limits/requests["vfio-dp/gpu"]: 1` | 申请 1 张直通卡 |
| `securityContext.privileged: false` | 关键：不需要特权容器 |
| `ls -l /dev/kvm /dev/vfio/vfio /dev/vfio/[0-9]*` | 列出 Allocate 放行的设备节点 |
| `echo GPU_BDF / VFIO_GROUPS / GPU_COUNT` | 打印注入的环境变量 |
| `echo NVIDIA_VISIBLE_DEVICES` | 应为 `void` |

**预期结果**：日志列出 `/dev/kvm`、`/dev/vfio/vfio` 与一个 `/dev/vfio/<group>` 节点，
`GPU_BDF`/`VFIO_GROUPS` 非空、`GPU_COUNT=1`、`NVIDIA_VISIBLE_DEVICES=void`：

```
== 注入的设备节点 ==
crw------- /dev/kvm
crw------- /dev/vfio/vfio
crw------- /dev/vfio/<group>
== Allocate 注入的环境变量 ==
GPU_BDF=<分到的卡地址>
VFIO_GROUPS=<对应组号>
GPU_COUNT=1
NVIDIA_VISIBLE_DEVICES=void
```

**失败怎么办**：设备节点缺失或变量为「未注入」，说明 Allocate 没成功——查 `/devices` 卡状态与插件日志；
容器内访问设备报 EPERM，确认是用本插件分配而非仅 hostPath 挂载。

## 两种互斥的节点模式与切换

**同一节点不支持两种 GPU 资源并存。** 一个节点只能是下面两种形态之一：

| 模式 | 卡的驱动 | 运行的插件 | 可调度资源 |
| --- | --- | --- | --- |
| **A：全直通** | **全部 GPU** 绑 `vfio-pci` | 仅本插件（节点打 `vfio-dp=enabled`） | 只有 `vfio-dp/gpu` |
| **B：全容器计算** | 全部 GPU 绑 `nvidia` | 仅 ACK 原生插件 | 只有 `nvidia.com/gpu` |

本插件用独立资源名 `vfio-dp/gpu` 与独立节点标签 `vfio-dp=enabled`，不复用 `nvidia.com/gpu`，
也不复用 `ack.node.gpu.schedule`，这样切换时只动本插件的标签，不影响 ACK 侧配置。
但**资源名独立不等于可以混合部署**：请不要把一部分卡留给 NVIDIA 驱动、另一部分做直通。

**图 2：两种互斥模式与切换。** 这张图说明两种模式下卡的驱动归属、运行的插件与可调度资源。

```mermaid
flowchart LR
  subgraph A["模式 A：全直通"]
    A1["全部卡绑 vfio-pci"]
    A2["仅 vfio-dp（vfio-dp=enabled）"]
    A3["可调度：vfio-dp/gpu"]
    A1 --> A2 --> A3
  end
  subgraph B["模式 B：全容器计算"]
    B1["全部卡绑 nvidia"]
    B2["仅 ACK 原生插件"]
    B3["可调度：nvidia.com/gpu"]
    B1 --> B2 --> B3
  end
  B ---|"预绑清单写入全部卡 + 打 vfio-dp=enabled + 重启"| A
  A ---|"清空预绑清单 + 去掉 vfio-dp=enabled + 重启"| B
```

切换做法：

| 目标 | 做法 |
| --- | --- |
| 节点改为**全直通** | 预绑清单写入**全部 GPU 的 BDF**（`lspci -Dn -d 10de:` 全量），装好预绑服务，打 `vfio-dp=enabled` 标签，重启节点 |
| 节点改回**全容器计算** | 清空预绑清单、去掉 `vfio-dp=enabled` 标签，重启节点让卡交回 NVIDIA 驱动 |
| 换资源名 | 改 DaemonSet 的 `RESOURCE_NAME` 环境变量，同时改业务 Pod 的 `resources` 键名 |

核对结果（全直通模式的参考输出，8 张卡）：

```bash
kubectl get node <NODE_NAME> -o json | \
  python3 -c "import json,sys;n=json.load(sys.stdin);print('capacity   ',{k:v for k,v in n['status']['capacity'].items() if 'gpu' in k});print('allocatable',{k:v for k,v in n['status']['allocatable'].items() if 'gpu' in k})"
# 期望：两行都是 {'vfio-dp/gpu': '8'}，且 nvidia.com/gpu 为 0 或不再出现
# capacity 含不健康设备，allocatable 才是可分配数；两者不一致说明有卡被判 Unhealthy
```

> **警告**
> **不要**把 `RESOURCE_NAME` 设成 `nvidia.com/gpu`。同一节点同一资源名不能有两个设备插件，
> 争抢同名资源会导致上报互相覆盖。

> **说明**
> 直通出去的卡对 NVML 不可见，不计入 `nvidia.com/gpu`；节点巡检可能报卡数不符或 `NvidiaDeviceLost`，属预期现象。
> 改节点标签会波及其它按该标签选节点的组件，改之前先列出受影响的 DaemonSet。
