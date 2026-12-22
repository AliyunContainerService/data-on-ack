---
sidebar_position: 7
title: 常见问题、清理与计费
---

## 常见问题


### FAQ-1：解绑命令一直不返回

现象：`echo <BDF> > /sys/bus/pci/drivers/nvidia/unbind` 卡住，内核日志出现
`NVRM: Attempting to remove device 0000:xx:00.0 with non-zero usage count!`，
栈停在 `os_delay` → `nv_pci_remove` → `unbind_store`。

原因：有进程一直打开这张卡的设备节点。NVIDIA 驱动要等引用计数归零才释放设备，
而 GPU 监控、健康巡检、显存快照类常驻进程会一直持有它。解绑不会超时退出，还可能把卡拖入半移除状态。

处理：先查持有者。

```bash
for p in /proc/[0-9]*; do
  ls -l $p/fd 2>/dev/null | grep -qE '/dev/nvidia[0-9]+' && echo "$p $(cat $p/comm)"
done
nvidia-smi                          # 看 Processes 列是否有进程
fuser -v /dev/nvidia* 2>/dev/null   # 覆盖全部 NVIDIA 节点（含 nvidiactl/uvm）
```

> **警告**
> `for` 循环输出为空**不代表没人持卡**：它只匹配 `/dev/nvidia0/1/...` 编号节点，
> 不覆盖 `/dev/nvidiactl`、`/dev/nvidia-uvm` 等控制节点。必须 `nvidia-smi`（Processes 列）与
> `fuser -v /dev/nvidia*` 也都为空才可继续 unbind，否则会死锁。

不属于您的进程不要动。改用开机预绑：先于 NVIDIA 驱动加载把目标卡交给 vfio-pci，监控就永远拿不到这张卡。
只有确认无持有者时，才用带超时的运行时换绑。

### FAQ-2：虚拟机起不来，日志里 BAR 分配失败

多半是 64 位 MMIO 窗口不够。用 `lspci -s <BDF> -vv | grep Region` 看每张卡 BAR 的大小，
按卡数放大 `PCI_HOLE64_GIB`，或直接留空让脚本自动取值。

### FAQ-3：容器里 `/dev/kvm` 或 `/dev/vfio/<组号>` 报 EPERM

用 hostPath 把设备节点挂进容器只是让它可见，不等于 device cgroup 放行。
必须由设备插件在 Allocate 时返回 `DeviceSpec`，kubelet 才会添加放行规则。这也是本文用插件而不是 hostPath 的原因。

### FAQ-4：容器启动报 `nvidia-container-cli: unknown device`

节点默认运行时可能是 nvidia-container-runtime。若 `NVIDIA_VISIBLE_DEVICES` 里填的是 PCI 地址，
它会去 NVML 里找这张卡，而 vfio 卡对 NVML 不可见。直通插件在 Allocate 时把该变量置为 `void` 关闭注入。

### FAQ-5：Pod 一直 Pending，或 PVC 不 Bound

按顺序检查：

1. 云盘与节点是否同可用区。用 `WaitForFirstConsumer` 的 StorageClass 可以避免跨区。
2. 申请容量是否小于快照的 `restoreSize`。
3. `dataSource` 是否写成了 `kind: PersistentVolumeClaim`。阿里云云盘 CSI 不支持 PVC 到 PVC 克隆，必须用 VolumeSnapshot。
4. 节点是否还有足够的直通资源。`kubectl describe pod <POD_NAME>` 看事件。
5. 节点是否被 cordon，或存在未容忍的污点。

### FAQ-6：删了 Pod 但云盘还在

检查 StorageClass 的 `reclaimPolicy`。`Retain` 会保留 PV 与云盘，需要手动删除。
本文用的 StorageClass 是 `Delete`。另外，用普通 PVC（非通用临时卷）时盘本来就不会随 Pod 删除。

### FAQ-7：虚拟机里只看到一张卡，但直通了两张

Windows 可能还在初始化第二张卡的驱动。等 30 到 60 秒再看，或确认设备状态：

```bash
powershell -c "Get-CimInstance Win32_VideoController | Select Name,PNPDeviceID,Status"
```

两条 NVIDIA 记录且 `Status=OK` 表示设备已就绪。

### FAQ-8：虚拟机命令服务返回上一条命令的旧输出

随附的 `guest-exec-server.ps1` 已为每条命令分配 GUID 唯一临时文件（`winvm-out-<id>.txt`），命令结束即清理，
正常情况下不会再读到上一条命令的输出。若仍出现旧输出，多半是母盘里装的是**早期版本**：输出重定向到固定文件，
用命令服务 `start` GUI 程序时，GUI 子进程继承并长期占用该文件句柄，后续命令无法写入而读到旧内容。

处理：把母盘内的 `guest-exec-server.ps1` 更新为随附版本（重新执行 `-Install`）；启动 GUI 程序仍建议改用 QMP
在交互桌面会话里启动（命令服务在会话 0 启动 GUI 会受会话隔离影响，界面不可见）：

```bash
python3 scripts/winvm-e2b.py qmp -- run "C:\\path\\app.bat"
```

### FAQ-9：envd 日志报 `socat: executable file not found`

envd 的端口转发辅助进程会尝试用 `socat` 把监听在 IPv6 回环的端口转发到 IPv4。
镜像里没有 `socat` 时会报这条错。若 exec 与 files 都正常，可以忽略；想消除就在镜像里装上 `socat`。

### FAQ-10：恢复后的卡报 `MSIX PBA outside of specified BAR`

说明该卡的 BAR 资源仍未正确分配（内核日志常伴随 `bridge window ... can't assign; no space`）。
先把它从 vfio-pci 解绑，避免插件继续把它广告出去导致 Pod 反复失败：

```bash
BDF=<BDF>
echo "" > /sys/bus/pci/devices/$BDF/driver_override
echo $BDF > /sys/bus/pci/drivers/vfio-pci/unbind
```

再按「GPU 可靠性」的 L2 恢复。**若 `lspci -Dnnk -s <BDF>` 显示该卡已变成 `1000:02b2` 占位端点、`resource` 全 0，
软件层恢复（remove+rescan、槽位 power、移除上游桥）实测无效，唯一手段是重启节点**（见「GPU 可靠性」的「占位端点」一节）。
重启前先 cordon + drain 优雅收走虚拟机。其余卡不受影响，业务可先用剩下的卡。

### FAQ-11：节点巡检报 GPU 数量不符或 NvidiaDeviceLost

直通给虚拟机的卡对 NVML 不可见，ACK 的 NVIDIA 设备插件与巡检组件看不到它们。这是预期现象，不是故障。

### FAQ-12：重启后 IOMMU 组号变了，写死组号的命令/YAML 失效

IOMMU 组号跨重启会变（实测同一张卡由 grp10 变 grp14）。不要在脚本、YAML、命令里写死组号：
组号运行时从 `/sys/bus/pci/devices/<BDF>/iommu_group` 解析；设备插件 Allocate 时注入 `VFIO_GROUPS`，
启动脚本缺省也从 sysfs 推导。若曾手填 `VFIO_GROUPS` 或 `/dev/vfio/<组号>`，重启后请删掉手填值让插件注入。
详见「GPU 可靠性」的「IOMMU 组号跨重启会变」。

## 清理与计费


### 删除临时资源

```bash
# 虚拟机（通用临时卷的系统盘会随 Pod 自动删除）
kubectl -n <NAMESPACE> delete pod -l app=winvm

# 池化沙箱：先缩容再删
kubectl -n <NAMESPACE> patch sandboxset winvm --type=merge -p '{"spec":{"replicas":0}}'
kubectl -n <NAMESPACE> delete sandboxset winvm

# 释放 E2B 认领
python3 scripts/winvm-e2b.py delete --id <SANDBOX_ID>

# 脚本 ConfigMap
kubectl -n <NAMESPACE> delete configmap winvm-launch
```

### 会持续计费的资源

删 Pod 不会删掉下面这些，请确认无用后再清理。

| 资源 | 说明 |
| --- | --- |
| 母盘云盘 | 装好系统与驱动的那块盘，删了要重装 |
| 快照 | 克隆的来源，按容量计费 |
| 手工创建的 PVC 及其云盘 | 用普通 PVC 时不会自动删 |
| GPU 裸金属节点 | 按量或包年包月，与虚拟机是否在跑无关 |
| 负载均衡 | 如果为 E2B 入口配置了 Ingress 负载均衡 |

查询与删除：

```bash
kubectl -n <NAMESPACE> get pvc,pv
kubectl -n <NAMESPACE> get volumesnapshot
kubectl -n <NAMESPACE> delete pvc <PVC_NAME>
kubectl -n <NAMESPACE> delete volumesnapshot <SNAPSHOT_NAME>
```

### 把节点还回普通 GPU 用途

见「从 B 或 C 回滚到 A」。要点：关掉开机预绑、去掉 cmdline 的 blacklist、把卡绑回 nvidia、
恢复节点标签、下线直通插件。

## 获取脚本与源码

本组件的全部脚本、manifests 与设备插件源码在仓库 `windows-gpu-vm/` 目录下：

| 路径 | 内容 |
| --- | --- |
| `windows-gpu-vm/scripts/` | 预检、预绑、启动、恢复、自动化与测试脚本 |
| `windows-gpu-vm/manifests/` | 设备插件 DaemonSet、快照与克隆、单卡/多卡/多 VM 与池化示例 |
| `windows-gpu-vm/vfio-dp/` | Go 设备插件源码、Dockerfile、Makefile |

构建设备插件镜像：

```bash
cd windows-gpu-vm/vfio-dp
make image IMG=<REGISTRY>/vfio-dp TAG=<TAG>
make push IMG=<REGISTRY>/vfio-dp TAG=<TAG>
```

在线文档与源码：仓库 `https://github.com/AliyunContainerService/data-on-ack` 的 `windows-gpu-vm/` 目录；本文对应 Pages 的「Windows GPU 虚拟机」章节。
