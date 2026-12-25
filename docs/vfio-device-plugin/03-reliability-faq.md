---
sidebar_position: 3
title: 健康门禁与常见问题
---

## 健康门禁与常见问题

插件在把一张卡标成 `Healthy` 之前做逐级健康判定，坏卡标 `Unhealthy` 并给出原因，调度器不会把它分给新的业务。
本页说明判定顺序、BAR/MSI-X 校验的权限取舍、可观测端点，以及掉链故障的识别与处置。

## 五级健康判定

**图 3：健康门禁判定顺序。** 这张图说明一张卡要依次通过哪些检查才会被标 Healthy，任一不通过即标 Unhealthy。

```mermaid
flowchart TB
  START["发现一张 GPU"] --> L1{"驱动为 vfio-pci<br/>且 vendor/class 匹配？"}
  L1 -->|"否"| SKIP["不广告（非直通卡）"]
  L1 -->|"是"| L2{"IOMMU group 存在且 viable？<br/>组内其他设备无驱动或同绑 vfio-pci/pci-stub"}
  L2 -->|"否"| U2["Unhealthy：iommu group ... not viable"]
  L2 -->|"是"| L3{"/dev/vfio/组号 与 /dev/kvm<br/>设备节点存在？"}
  L3 -->|"否"| U3["Unhealthy：missing device node / missing /dev/kvm"]
  L3 -->|"是"| L4{"BAR 地址门禁通过？<br/>flags≠0 的 BAR 起始地址非 0"}
  L4 -->|"否"| U4["Unhealthy：BAR unhealthy: ... address is 0"]
  L4 -->|"是"| L5{"MSI-X PBA 校验<br/>（需 SYS_ADMIN）"}
  L5 -->|"PBA 越界/未分配"| U5["Unhealthy：BAR unhealthy: MSI-X PBA ..."]
  L5 -->|"通过 / 无 SYS_ADMIN 跳过"| OK["Healthy：可分配给业务"]

  classDef risk fill:#FCE8E6,stroke:#C5221F,color:#111111
  classDef ok fill:#E6F4EA,stroke:#137333,color:#111111
  class U2,U3,U4,U5 risk
  class OK ok
```

| 级别 | 检查 | 不通过的典型原因 |
| --- | --- | --- |
| 1 | 驱动为 `vfio-pci`，vendor/class 匹配 | 卡还绑在 nvidia，或不是 GPU |
| 2 | IOMMU group 存在且 viable | 组内并入上游桥等其他设备（`foreign driver on: ...(pcieport)`） |
| 3 | `/dev/vfio/<group>` 与 `/dev/kvm` 节点存在 | 预绑/udev 未补齐设备节点，或 KVM 不可用 |
| 4 | BAR 地址门禁 | 掉链重枚举后大 BAR 未分配（起始地址为 0） |
| 5 | MSI-X PBA 校验（能力自适应） | PBA 引用的 BAR 未分配，或 ReBAR 掉档导致 PBA 越界 |

## BAR 地址门禁与 MSI-X 能力自适应

- **BAR 地址门禁（任何权限下都生效）**：读 sysfs 的 `resource`，判据为「**flags≠0 且 start==0 即坏**」，
  不看 end，也不限于内存 BAR。掉链重枚举后大 BAR 未分配的卡在这一步被拦下，无需任何 capability。
- **MSI-X PBA 校验（需要 `SYS_ADMIN`）**：读 `config` 走 capability 链表，确认 PBA 引用的 BAR 已分配，
  且 `offset + 8` 不超过该 BAR 大小。

权限事实（参考环境真卡实测）：Linux 对**没有 `CAP_SYS_ADMIN`** 的进程只返回 PCI 配置空间的前 **64 字节**，
无法遍历 capability 链表。同一张真卡，`drop:[ALL]`（`CapEff=0`）下 `wc -c < config` = **64**（capptr=0x40），
加 `SYS_ADMIN`（`CapEff=0000000000200000`）后 config = **4096**；两种权限下 `resource` 都可读。

### 出厂默认授予 SYS_ADMIN：取舍与后果

出厂 DaemonSet 为 `privileged: false` + `capabilities: {drop: ["ALL"], add: ["SYS_ADMIN"]}`（**仍不是特权容器**），
`SYS_ADMIN` 仅用于读取完整 PCI 配置空间做 MSI-X 校验。之所以默认授予：本项目真实遇到过的故障形态正是
「掉链重枚举后 Resizable BAR 掉回最小档」，这类卡的 BAR 起始地址非 0，**只有 MSI-X PBA 校验能识别**。

| 配置 | BAR 地址门禁 | MSI-X 校验 | 后果 |
| --- | --- | --- | --- |
| A：`drop: ALL` + `add: SYS_ADMIN`（出厂默认，推荐） | 生效 | 生效（`msixCheck=done`） | 门禁完整，ReBAR 掉档坏卡标 Unhealthy，不分给业务 |
| B：仅 `drop: ALL`（去掉 SYS_ADMIN） | 生效 | 跳过（`msixCheck=skipped-truncated-config`，一次性 Warn） | 「BAR 地址非 0 但 ReBAR 掉档导致 PBA 越界」的坏卡被判 Healthy，可能「插件说健康、虚拟机起不来」 |

两种配置片段：

```yaml
# 配置 A（出厂默认，推荐）：门禁完整
securityContext:
  privileged: false
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities: {drop: ["ALL"], add: ["SYS_ADMIN"]}
```

```yaml
# 配置 B（收紧权限）：只剩 BAR 地址校验，ReBAR 掉档类坏卡会漏检
securityContext:
  privileged: false
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities: {drop: ["ALL"]}
```

代码是**能力自适应**的：两种配置都能正常运行，跳过时既有 `Warn` 日志，也有 `/devices` 的 `msixCheck` 字段可查，
不会静默假装校验过。

### 两条 Unhealthy 文案（不混用）

| 分支条件 | 文案 |
| --- | --- |
| PBA 引用的 BAR 大小为 0（未分配） | `MSI-X PBA in BAR%d but that BAR is unassigned` |
| BAR 大小 > 0 但 `offset+8` 越界 | `MSI-X PBA offset 0x%x outside BAR%d (size 0x%x)` |

上述 BAR/MSI-X 异常分支的输出字符串来自**构造 sysfs 夹具，真机未复现**（真卡当前全部 Healthy），例如：

```
<BDF>/grp<N>/Unhealthy(BAR unhealthy: MSI-X PBA in BAR0 but that BAR is unassigned)
<BDF>/grp<N>/Unhealthy(BAR unhealthy: MSI-X PBA offset 0xba0000 outside BAR0 (size 0x400000))
```

真机实测出现过的 Unhealthy 是设备节点缺失 `Unhealthy(missing device node /dev/vfio/<group>)`
与 IOMMU 组不可用 `Unhealthy(iommu group ... not viable, foreign driver on: ...(pcieport))`。

## 可观测：/healthz 与 /devices

| 端点 | 作用 |
| --- | --- |
| `/healthz` | 注册成功返回 200，未注册返回 503。DaemonSet 用 `tcpSocket: 8080` 做 liveness（只判进程/端口存活），`/healthz` 做 readiness（注册态），避免 kubelet 长时不可达时反复重启容器 |
| `/devices` | JSON 输出每张卡的 BDF、group、驱动、组成员、`groupViable`、`groupNodeExists`、`barHealthy`、`msixCheck`、`healthy` 与不健康原因 |

查看每张卡的判定：

```bash
kubectl -n <NAMESPACE> exec <DP_POD> -- wget -qO- http://127.0.0.1:8080/devices
```

`msixCheck` 取值：`done`（已校验）、`skipped-truncated-config`（无 SYS_ADMIN 跳过）、`no-msix`、`no-cap-list`。
结构化 JSON 日志覆盖发现、注册、分配、设备变化、异常与降级。

## 掉链与「占位端点」形态

虚拟机被强杀等情况下，个别 PCIe 槽位可能掉链，宿主热移除后重新枚举。内核日志会出现 `Link Down` / `Card not present`。
掉链后有两种形态：

**形态一：卡仍是 GPU，但 BAR/驱动异常。** 大 BAR 未分配、Resizable BAR 掉回最小档、驱动绑定丢失或 IOMMU 组号变化。
插件的健康门禁会把这类卡标 Unhealthy（BAR 地址门禁或 MSI-X 校验）。这类卡可按分级恢复处理（解绑→写回 ReBAR 满档→
`remove`+`rescan`→重绑 vfio-pci），恢复后复验通过再交给业务。

**形态二：重枚举为交换机占位端点（软件恢复无效，必须重启）。** 实测有三个识别信号：

1. `lspci -Dnnk -s <BDF>` 的 vendor/device 变成 `1000:02b2`（`Broadcom / LSI Virtual PCIe Placeholder Endpoint`，
   class `0880`），不再是 `10de:`（NVIDIA）。
2. `cat /sys/bus/pci/devices/<BDF>/resource` 七行**全 0**。
3. 插件把该卡移出可分配集合：`vfio-dp/gpu` 数量下降（实测 4→3），日志出现 `device set changed, pushing update`。

这种形态下**软件层恢复手段实测全部无效**：`remove`+`rescan`、给槽位 `power` 写 0（读回仍为 1，槽位由平台/固件管理）、
移除上游桥再整总线 `rescan`，端点都仍是 `1000:02b2`。unbind/rebind 也不适用——端点已不是 GPU。
**唯一有效手段是重启节点**（warm reboot，或 ECS 侧 stop→start 让平台重新挂载 GPU）。
实测重启后该卡恢复 `10de:` 真卡身份并自动绑回 vfio-pci、BAR 恢复满档、`vfio-dp/gpu` 回到原数量。
重启前请先 `kubectl cordon` + `kubectl drain` 优雅收走业务，避免强杀虚拟机又造成新的掉链。

> **说明**
> 一旦识别为占位端点（上面三个信号），不要在软件层反复尝试，直接安排维护窗口重启。其余健康卡不受影响，业务可先用剩下的卡。

## 红线：不要对直通 GPU 做 ACPI 热拔插

把整卡直通给虚拟机后，**不要**用 QMP `device_del` 摘卡，也不要用 `device_add` 往运行中的虚拟机里补卡。
需要释放这张卡，请走优雅关机：`SIGTERM` → QMP `system_powerdown` → 等待虚拟机退出。

实测后果（参考环境，内核 `6.6.102`）：即使把 GPU 挂在 `pcie-root-port` 下、`device_del` 被 QEMU 接受，
宿主内核仍会报 `refcount_t: underflow; use-after-free`，栈为
`vfio_pci_dma_buf_cleanup → vfio_pci_core_close_device`。随后：

- QEMU 主循环阻塞，QMP 与虚拟机内命令全部超时；
- 容器无法退出，Pod 长期 `Terminating`；参考环境中 `crictl stop` 与 kubelet 的 KillContainer 均超时；
- 该内核线程持有 PCI 的 rescan/remove 全局锁，**整节点的热插拔随之瘫痪**：
  新云盘挂不上（`AttachVolume` 成功但设备不枚举），连 `echo 1 > /sys/bus/pci/rescan` 都会挂住；
- 连正常 `systemctl reboot` 都会被卡住，最终只能在云侧强制重启实例。

> **警告**
> **不要强制删除**卡住的 Pod（`kubectl delete pod --force --grace-period=0`）。
> 原因是：强删只让调度器释放这张卡的分配额度，内核却仍然持有设备；这张卡随后会被分给新虚拟机，
> 而设备实际不可用。保持 `Terminating` 反而是安全状态——调度器不会把它分给新负载。
> 清除卡住的内核线程需要维护窗口重启节点。

因此本方案在设计上**不依赖也不提供** GPU 热插拔：卡在虚拟机启动时一次性挂好，释放靠优雅关机。
设备插件本身也从不 bind/unbind 驱动，两者是同一条边界。

## IOMMU 组号跨重启会变

实测同一张卡的 IOMMU 组号会变化：参考环境中一张卡在节点重启前被解析为 `grp10`、重启后变为 `grp14`；同一张卡在掉链重枚举期间还出现过 `grp11`。因此**任何脚本、YAML、文档都不得写死组号**：

- 组号一律运行时从 `/sys/bus/pci/devices/<BDF>/iommu_group` 解析（`basename $(readlink ...)`）。
- 插件在 Allocate 时注入 `VFIO_GROUPS`，您不需要手填。
- 本文示例里的 `grp68/grp39/...` 只是参考时刻的样例值，会随设备枚举与重启变化，不要照抄进命令。

## 常见问题

### FAQ-1：解绑 NVIDIA 驱动一直不返回

有进程常驻打开这张卡的设备节点（监控、巡检、显存快照类）。驱动要等引用计数归零才释放，解绑不会超时退出，
还可能把卡拖入半移除态。先查持有者：

```bash
for p in /proc/[0-9]*; do
  ls -l $p/fd 2>/dev/null | grep -qE '/dev/nvidia[0-9]+' && echo "$p $(cat $p/comm)"
done
nvidia-smi                          # 看 Processes 列
fuser -v /dev/nvidia* 2>/dev/null   # 覆盖全部 NVIDIA 节点（含 nvidiactl/uvm）
```

> **警告**
> `for` 循环输出为空**不代表没人持卡**：它只匹配编号节点，不覆盖 `/dev/nvidiactl`、`/dev/nvidia-uvm`。
> 必须 `nvidia-smi` 与 `fuser` 也都为空才可继续。共享节点改用开机预绑，让监控从一开始就拿不到这些卡。

### FAQ-2：容器里 `/dev/kvm` 或 `/dev/vfio/<组号>` 报 EPERM

hostPath 挂载只是让设备可见，不等于 device cgroup 放行。必须由本插件在 Allocate 返回 `DeviceSpec`，
kubelet 才添加放行规则。确认 Pod 是通过 `vfio-dp/gpu` 资源分配，而非仅 hostPath。

### FAQ-3：容器启动报 nvidia-container-cli: unknown device

节点默认运行时可能是 nvidia-container-runtime，`NVIDIA_VISIBLE_DEVICES` 填 BDF 会让它去 NVML 找卡，
而 vfio 卡对 NVML 不可见。本插件在 Allocate 把该变量置 `void` 关闭注入；若您手动设了该变量，请删掉。

### FAQ-4：资源数为 0 或与预绑卡数不符

用 `/devices` 看每张卡的判定原因：常见是 group 不可用（组内并入上游桥）、设备节点缺失、BAR 未分配。
直通出去的卡对 NVML 不可见，不计入 `nvidia.com/gpu`，巡检报卡数不符属预期。

### FAQ-5：重启后插件自恢复

节点重启后，开机预绑完成、插件注册成功，首帧 `listandwatch initial` 即上报全部健康卡（参考环境实测重启后 4 卡全 Healthy）。
若重启后卡数不对，先确认预绑是否生效（`lspci` 目标卡 `vfio-pci`、`/dev/vfio/` 有 group 节点），再看 `/devices`。

### FAQ-6：升级 DaemonSet 时报 `livenessProbe...: Forbidden: may not specify more than 1 handler type`

**现象**：把已在运行的 DaemonSet 升级到本版本（liveness 用 `tcpSocket`、readiness 用 `/healthz`）时，
`kubectl apply` 报：

```
The DaemonSet "vfio-dp" is invalid: spec.template.spec.containers[0].livenessProbe.tcpSocket:
Forbidden: may not specify more than 1 handler type
```

**原因**：不是 manifest 写错。旧版本的 liveness 用的是 `httpGet`，`kubectl apply` 做合并时把旧的 `httpGet`
与新的 `tcpSocket` **同时保留**在同一个探针里；一个探针只能有一种 handler，于是被 API Server 拒绝。
反方向（旧 `tcpSocket` → 新 `httpGet`）在同样缺少该注解时也会触发。

**什么时候会踩到**：当线上对象**没有** `kubectl.kubernetes.io/last-applied-configuration` 注解时最容易踩——
例如它是用 `kubectl create`、Helm 或某个控制器创建的。此时 `kubectl apply` 缺少三方合并的基准，
只会把线上对象与新配置两方合并，旧 handler 不会被删掉。报错前通常先看到这条警告：

```
Warning: resource daemonsets/vfio-dp is missing the kubectl.kubernetes.io/last-applied-configuration
annotation which is required by kubectl apply. kubectl apply should only be used on resources created
declaratively by either kubectl create --save-config or kubectl apply. The missing annotation will be
patched automatically.
```

如果对象本来就是 `kubectl apply` 管的、注解齐全，三方合并会删掉旧 handler，通常不会报这个错。

**怎么办**：改用整体替换，或先删后建。

```bash
# 方式一：整体替换（推荐；已用 server-side dry-run 验证可通过 API Server 校验）
kubectl -n <NAMESPACE> replace -f manifests/vfio-dp-daemonset.yaml

# 方式二：先删后建；加 --cascade=orphan 可保留正在运行的插件 Pod，避免瞬断
kubectl -n <NAMESPACE> delete ds vfio-dp --cascade=orphan
kubectl -n <NAMESPACE> apply -f manifests/vfio-dp-daemonset.yaml
```

> **说明**
> 服务端 apply（`--server-side --force-conflicts`）在这种场景下**同样会被拒绝**，不要指望它解决：
> `--force-conflicts` 只解决同一字段的归属冲突，不会移除别人写入的另一种 handler。
> 探针 handler 类型变更请用 `replace` 或先删后建。
