---
sidebar_position: 2
title: 快速开始
---

## 快速开始


六个步骤跑完，您会得到一台单卡 Windows 虚拟机，系统盘从快照克隆、删 Pod 自动删盘。
先克隆仓库并进入组件目录，后续命令均在该目录下执行：

```bash
git clone https://github.com/AliyunContainerService/data-on-ack.git
cd data-on-ack/windows-gpu-vm
```

### 步骤一：预检节点（必做）

**目的**：确认节点具备直通条件。跳过这一步，后面的失败会表现为 Pod 起不来或 QEMU 报错，排查成本高。

**前置**：无。

**操作**：把 `scripts/winvm-preflight.sh` 拷到节点上执行。

```bash
sudo bash winvm-preflight.sh --skip-k8s
```


参数说明：

| 参数 | 含义 | 取值建议 |
| --- | --- | --- |
| `--skip-k8s` | 只查宿主，不查 Kubernetes | 节点上通常没有 kubeconfig，加这个 |
| `--k8s-only --node <NODE_NAME>` | 只查 Kubernetes 侧 | 在有 kubeconfig 的运维机上执行 |
| `--resource <资源名>` | 自定义直通资源名 | 默认 `vfio-dp/gpu`，改过插件配置才需要 |
| `--post-test` | 测试后检查卡健康 | 见「GPU 可靠性」 |

**预期结果**：末尾出现汇总，`FAIL=0`。参考环境的输出节选：

```
[PASS] CPU 支持硬件虚拟化（svm）
[PASS] /dev/kvm 可读写
[PASS] IOMMU 已启用：/sys/kernel/iommu_groups 共 316 组
[PASS] 模块 vfio_pci 已加载
[PASS] 发现 8 张 GPU
[WARN] 有进程常驻持有 /dev/nvidia* 设备节点：...
        remediation: 这些卡运行时 unbind 会阻塞...请改用「启动时预绑」
PASS=16  WARN=4  FAIL=0
```

样例里的 IOMMU 组数（316）与 GPU 数（8）是参考时刻的值，会随设备枚举变化；IOMMU **组号**也会跨重启变化，
不要写死（见「GPU 可靠性」的「IOMMU 组号跨重启会变」）。

`WARN` 不阻塞流程，但请按 `remediation` 判断是否处理。其中「有进程常驻持有」这条，正是步骤二必须重启的原因。

**失败怎么办**：`FAIL` 项按输出的 `remediation` 处理后重跑。IOMMU 未开启需要在 BIOS 与内核 cmdline 打开并重启；
`/dev/kvm` 不存在需要加载 `kvm_intel` 或 `kvm_amd`。

Kubernetes 侧在运维机上补跑：

```bash
bash winvm-preflight.sh --k8s-only --node <NODE_NAME>
```

预期 `PASS=5 WARN=0 FAIL=0`，其中会列出节点上报的 GPU 资源、CSI 驱动、StorageClass、VolumeSnapshotClass 与可用区。

**图 2：GPU 分配与直通链路。** 这张图说明从调度器到虚拟机看到卡，中间每一步谁在做什么。

```mermaid
sequenceDiagram
  autonumber
  participant S as 调度器
  participant K as kubelet
  participant D as 设备插件
  participant P as 业务 Pod
  participant Q as QEMU
  participant W as 您的 Windows 虚拟机
  S->>K: Pod 申请 N 张可直通 GPU
  K->>D: Allocate（指定 N 张卡）
  Note over D: 只读 sysfs 校验：<br/>驱动=vfio-pci、group 可用、BAR 正常<br/>任一不合格则整体失败，不半分配
  D-->>K: DeviceSpec：/dev/kvm、/dev/vfio/vfio、/dev/vfio/组号 ×N
  D-->>K: 环境变量：GPU 的 PCI 地址列表、组号列表
  Note over K: 据 DeviceSpec 放行 device cgroup<br/>只挂 hostPath 不会放行
  K->>P: 启动容器（设备已可访问）
  P->>Q: 启动脚本按环境变量拼 vfio-pci 参数
  Q->>W: 整卡直通
  W-->>P: nvidia-smi 可见 N 张卡
```

### 步骤二：把目标 GPU 在开机时绑给 vfio-pci（必做，需重启一次）

**图 3：驱动绑定与预绑时机。** 这张图说明为什么预绑必须早于 NVIDIA 驱动加载，以及运行时换绑的前提。

```mermaid
flowchart TB
  BOOT["节点开机"] --> PRE["预绑服务运行<br/>约束：必须早于 NVIDIA 驱动加载"]
  PRE -->|"逐设备 driver_override"| VFIO["GPU 绑定 vfio-pci<br/>可直通给虚拟机"]
  PRE -->|"预绑完成后再加载 NVIDIA"| NV["其余 GPU 绑定 nvidia<br/>给普通 GPU 容器用"]
  NV --> HOLD["监控 / 巡检 / 显存快照类进程<br/>常驻打开设备节点"]
  HOLD --> DEAD["此时运行时解绑会阻塞<br/>驱动等引用计数归零，可能拖入半移除态"]
  NV -->|"前提：该卡无任何进程持有"| OK["运行时换绑可行<br/>driver_override + 超时解绑 + 重新探测"]
  OK --> VFIO
  VFIO -->|"清空 driver_override + 解绑 + 重新探测"| NV

  classDef gpu fill:#E8F0FE,stroke:#1A73E8,color:#111111
  classDef risk fill:#FCE8E6,stroke:#C5221F,color:#111111
  classDef ok fill:#E6F4EA,stroke:#137333,color:#111111
  classDef cp fill:#F1F3F4,stroke:#5F6368,color:#111111
  class VFIO,NV gpu
  class HOLD,DEAD risk
  class OK,PRE ok
  class BOOT cp
```

**目的**：让目标 GPU 在 NVIDIA 驱动加载之前就归 vfio-pci 所有，这样监控类进程永远拿不到这些卡，
后续直通才稳定。不做这一步，运行时解绑会被常驻持卡进程阻塞。

**前置**：步骤一通过。已确定要直通哪些卡。

**操作**：在节点上执行。

```bash
# 1. 查出 GPU 的 PCI 地址
lspci -Dnn | grep -i nvidia

# 2. 写入要直通的卡（一行一个 BDF；不写入的卡仍归 NVIDIA，可给普通 GPU 容器用）
#    把 <BDF_1> <BDF_2> ... 换成上一步 lspci -Dnn 输出里您选定的地址
mkdir -p /etc/winvm
printf '%s\n' <BDF_1> <BDF_2> > /etc/winvm/vfio-bdfs.conf

# 3. 安装预绑脚本与开机单元
install -m 0755 scripts/vfio-prebind.sh /usr/local/bin/vfio-prebind.sh
install -m 0644 scripts/vfio-prebind.service /etc/systemd/system/vfio-prebind.service
systemctl daemon-reload
systemctl enable vfio-prebind.service

# 4. 阻止 udev 抢先加载 NVIDIA 驱动（预绑脚本会在绑好之后自己加载）
grubby --update-kernel=ALL --args="modprobe.blacklist=nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm"
```

参考环境的取值示例（仅供对照，请换成您自己的 BDF；`0001:04:00.0` 这类 domain=0001 的地址是参考机型特有的）：

```bash
# 参考机型 8 卡中直通 4 张时的写法
printf '%s\n' 0000:96:00.0 0000:d7:00.0 0000:ed:00.0 0001:04:00.0 > /etc/winvm/vfio-bdfs.conf
```

参数说明：

| 项 | 含义 | 取值建议 | 改错的后果 |
| --- | --- | --- | --- |
| `/etc/winvm/vfio-bdfs.conf` | 要直通的卡列表 | 只写确实要给虚拟机的卡 | 写多了会减少可用 GPU 容器资源；写错 BDF 该行被跳过 |
| `modprobe.blacklist` | 阻止自动加载 NVIDIA 模块 | 与预绑单元配套使用 | 不加会被 udev 抢先加载，预绑失效 |
| 预绑单元的 `Before=` | 早于 kubelet、containerd、persistenced | 保持默认 | 晚于 NVIDIA 加载则预绑无效 |

> **警告**
> 不要使用 `vfio-pci.ids=<厂商ID>:<设备ID>` 这种内核参数。它会按型号绑走**所有**同型号卡，
> 包括您本想留给普通 GPU 容器的卡。本文只用逐设备的 `driver_override`。

然后排空并重启节点：

```bash
kubectl cordon <NODE_NAME>
kubectl drain <NODE_NAME> --ignore-daemonsets --delete-emptydir-data --timeout=120s
# 通过 ECS 控制台或 CLI 重启该节点
```

> **说明**
> 如果节点上有不受控制器管理的裸 Pod，`drain` 会拒绝删除它们。此时只做 `cordon` 也可以，
> 重启后这些 Pod 会由 kubelet 重新拉起。

**预期结果**：重启后在节点上执行 `cat /var/log/vfio-prebind.log`，每张卡一行 `BIND`：

```
=== vfio-prebind 2026-12-22T06:37:14Z ===
disable_idle_d3=Y
BIND 0000:96:00.0 driver=vfio-pci iommu_group=68
BIND 0000:d7:00.0 driver=vfio-pci iommu_group=39
BIND 0000:ed:00.0 driver=vfio-pci iommu_group=14
BIND 0001:04:00.0 driver=vfio-pci iommu_group=295
```

再确认设备节点与剩余卡：

```bash
ls /dev/vfio/          # 出现每张卡对应的 group 号，以及 vfio
nvidia-smi -L          # 只列出未直通的那些卡
kubectl uncordon <NODE_NAME>
```

**失败怎么办**：日志出现 `SKIP <BDF>: already bound to nvidia` 说明预绑晚于 NVIDIA 加载，
检查 blacklist 是否生效（`cat /proc/cmdline`）与单元是否 enabled。
出现 `SKIP <BDF>: not present` 说明 BDF 写错，用 `lspci -Dnn` 复核。

### 步骤三：部署设备插件（必做）

**目的**：让 Kubernetes 知道节点上有几张可直通的卡，并在分配时把 `/dev/kvm` 与 `/dev/vfio/<group>`
交给容器。不做这一步，调度器无法分配 GPU，容器内访问设备会被 cgroup 拒绝。

**前置**：步骤二完成，`/dev/vfio/` 下已有 group 节点。

**操作**：

```bash
kubectl label node <NODE_NAME> winvm-vfio=enabled
kubectl apply -f manifests/vfio-dp-daemonset.yaml
```

部署前请把 YAML 中的镜像地址 `<REGISTRY>/<NAMESPACE>/vfio-dp:v2.1.0`、命名空间与 `<PULL_SECRET>` 换成您的值
（tag 固定 `v2.1.0`，与 `vfio-dp/Makefile` 的 `TAG` 一致）。
镜像用仓库 `vfio-dp/` 的源码与 Dockerfile 自行构建：

```bash
cd vfio-dp
docker build -t <REGISTRY>/<NAMESPACE>/vfio-dp:v2.1.0 .
docker push <REGISTRY>/<NAMESPACE>/vfio-dp:v2.1.0
```

无法直连 Docker Hub / Go 模块代理时，用 `--build-arg` 覆盖三个 ARG：
`GO_BUILDER_IMAGE`（默认 `golang:1.23-alpine`）、`RUNTIME_IMAGE`（默认 `alpine:3.20`）、`GOPROXY`（默认 `https://proxy.golang.org,direct`），例如：

```bash
docker build -t <REGISTRY>/<NAMESPACE>/vfio-dp:v2.1.0 \
  --build-arg GO_BUILDER_IMAGE=<MIRROR>/library/golang:1.23-alpine \
  --build-arg RUNTIME_IMAGE=<MIRROR>/library/alpine:3.20 \
  --build-arg GOPROXY=https://goproxy.cn,direct .
```

参数说明：

| 项 | 含义 | 取值建议 | 改错的后果 |
| --- | --- | --- | --- |
| 节点标签 `winvm-vfio=enabled` | 插件的 nodeSelector | 与 YAML 中一致 | 不一致则插件不调度到该节点 |
| `RESOURCE_NAME` | 上报的资源名 | 默认 `vfio-dp/gpu` | 与 ACK 的 `nvidia.com/gpu` 同名会冲突 |
| `WATCH_PERIOD_SECONDS` | 设备变化轮询周期 | 默认 5 秒 | 调大则设备变化发现变慢 |
| `privileged` / `capabilities` | 权限 | 出厂 `privileged: false` + `drop: ALL` + `add: SYS_ADMIN`（仍非特权，门禁完整）；`SYS_ADMIN` 仅用于读完整 PCI 配置空间做 MSI-X 校验 | 去掉 `SYS_ADMIN` 后 MSI-X 校验跳过并 Warn，ReBAR 掉档坏卡会被判健康（见「GPU 可靠性」两种配置对照） |

**预期结果**：

```bash
kubectl -n <NAMESPACE> logs -l app=vfio-dp --tail=5
kubectl get node <NODE_NAME> -o jsonpath='{.status.capacity.vfio-dp\/gpu}'
```

第二条命令应输出预绑的卡数（参考环境为 `4`）。资源名是 `vfio-dp/gpu`，jsonpath 里把 `/` 转义为 `\/`；
若写成 `vfio-dp\.com/gpu` 会得到空输出，那是资源名写错，不是插件没上报。

日志应包含注册与发现记录，数量与实际预绑卡数一致：

```
{"msg":"registered with kubelet","resource":"vfio-dp/gpu","endpoint":"vfio-dp.sock","attempt":1}
{"msg":"listandwatch initial","count":4,"devices":"0000:96:00.0/grp68/Healthy 0000:d7:00.0/grp39/Healthy 0000:ed:00.0/grp14/Healthy 0001:04:00.0/grp295/Healthy"}
```

**失败怎么办**：Pod 不运行先查 nodeSelector 与镜像拉取；日志报注册失败通常是 kubelet 目录未挂载正确；
资源数为 0 而卡已预绑，用 `kubectl -n <NAMESPACE> exec <DP_POD> -- wget -qO- http://127.0.0.1:8080/devices`
看每张卡的判定原因（例如 group 不可用或 BAR 异常）。

### 步骤四：给母盘打快照（必做）

**目的**：快照是后续所有克隆盘的来源。没有快照就没有可克隆的系统盘。

**前置**：母盘已装好系统与驱动，且虚拟机已**干净关机**（在线打快照可能得到不一致的文件系统）。

**操作**：`manifests/snapshot-and-clone.yaml` 含两段：VolumeSnapshot（第一段）与母盘 PVC（第二段）；
克隆 Pod 在 `manifests/pod-single-gpu.yaml`，不在此文件。把 VolumeSnapshot 的 `source.persistentVolumeClaimName`
换成您的母盘 PVC 名。若母盘云盘还没做成 PVC，把第二段 PVC 的 `volumeName: "<PV_NAME>"` 换成**绑定该云盘的 PV 名**后整文件应用
（云盘 ID 写在静态 PV 的 `spec.csi.volumeHandle`，见该 YAML 注释里的静态 PV 示例）；
若母盘 PVC 已存在，只应用第一段快照即可：

```bash
# 母盘 PVC 已存在：只应用 VolumeSnapshot（截取第一个 --- 之前的文档）
sed -n '1,/^---$/p' manifests/snapshot-and-clone.yaml | kubectl -n <NAMESPACE> apply -f -
# 母盘 PVC 尚未创建：先把 <PV_NAME> 换成绑定母盘云盘的 PV 名（云盘 ID 在静态 PV 的 volumeHandle），再连同第二段 PVC 一起应用
# kubectl -n <NAMESPACE> apply -f manifests/snapshot-and-clone.yaml
kubectl -n <NAMESPACE> get volumesnapshot
```

参数说明：

| 字段 | 含义 | 取值建议 |
| --- | --- | --- |
| `source.persistentVolumeClaimName` | 母盘 PVC | 指向已 Bound 的母盘 PVC |
| `volumeSnapshotClassName` | 快照类 | 阿里云云盘用 `alibabacloud-disk-snapshot` |
| `volumeName`（PVC 段） | 绑定母盘云盘的 PV 名 | 静态绑定已有云盘时填 `<PV_NAME>`（`kubectl get pv` 查）；**不是云盘 ID**——云盘 ID 在静态 PV 的 `spec.csi.volumeHandle` |
| `spec.resources.requests.storage`（PVC 段） | 母盘容量 | 与实际云盘一致 |

**预期结果**：

```
NAME             READYTOUSE   SOURCEPVC   RESTORESIZE   SNAPSHOTCLASS               AGE
winvm-sys-snap   true         winvm-sys   128Gi         alibabacloud-disk-snapshot   60s
```

`READYTOUSE=true` 才能用于克隆。`RESTORESIZE` 决定克隆盘的最小容量。

**失败怎么办**：一直 `false` 时看 `kubectl -n <NAMESPACE> describe volumesnapshot` 的事件，
常见原因是快照类不存在、母盘 PVC 未 Bound、或云盘状态不允许打快照。

### 步骤五：投放启动脚本（必做）

**目的**：把通用启动脚本与 QMP 工具放进集群，供虚拟机 Pod 挂载使用。

**前置**：无（可与步骤四并行）。

**操作**：

```bash
kubectl -n <NAMESPACE> create configmap winvm-launch \
  --from-file=scripts/launch-winvm.sh --from-file=scripts/winvm-qmp.py
```

**预期结果**：`configmap/winvm-launch created`。

**失败怎么办**：后续 Pod 报找不到脚本时，确认 ConfigMap 名与 Pod YAML 中 `configMap.name` 一致，
且 `subPath`/挂载路径与 `command` 中的路径一致。

### 步骤六：起第一台虚拟机并验证（必做）

**目的**：验证整条链路：调度到卡、克隆出盘、Windows 启动、GPU 在虚拟机内可用。

**前置**：步骤一到五全部完成；`<IMAGE>` 已按「概述与准备」的「虚拟机镜像与 guest 命令服务」构建，
母盘内已安装 guest 命令服务（否则下面的 `curl ... ?cmd=nvidia-smi` 拿不到 `rc=0`）。

**操作**：编辑 `manifests/pod-single-gpu.yaml`（单卡克隆 Pod），替换 `<IMAGE>`、`<PULL_SECRET>`、
`<NODE_NAME>`、`<WORK_DIR>`、`<SNAPSHOT_NAME>`，然后应用。Pod 名以该 YAML 的 `metadata.name` 为准（示例 `winvm-clone-a`）。

```bash
kubectl apply -f manifests/pod-single-gpu.yaml
kubectl -n <NAMESPACE> get pvc
kubectl -n <NAMESPACE> logs winvm-clone-a | head -20
```

关键参数说明：

| 字段 | 含义 | 取值建议 | 改错的后果 |
| --- | --- | --- | --- |
| `resources.limits["vfio-dp/gpu"]` | 直通卡数 | 单卡填 1 | 超过节点可用数则 Pod Pending |
| `ephemeral.volumeClaimTemplate...storage` | 克隆盘容量 | 不小于快照 `RESTORESIZE` | 小于则 provisioning 失败 |
| `dataSource` | 克隆来源 | `kind: VolumeSnapshot` | 写成 PVC 会报不支持克隆（FAQ-5） |
| `volumeMode: Block` + `volumeDevices` | 以块设备给 QEMU | 保持 | 用 Filesystem 会多一层开销 |
| `capabilities.add` | 非特权所需能力 | 保持本文五个 | 少了会出现 memlock 或设备访问失败 |
| `terminationGracePeriodSeconds` | 优雅关机宽限期 | 由启动脚本 `SHUTDOWN_WAIT`(90)+`SHUTDOWN_MARGIN`(30) 推导，默认 120；`winvm-mkpod.sh` 自动取该常量 | 太短（≤`SHUTDOWN_WAIT`）会强杀 QEMU，增加 GPU 掉链风险 |

**预期结果**：PVC 几秒内 Bound，名字是 `<Pod名>-cloudsys`：

```
NAME                     STATUS   VOLUME                   CAPACITY   STORAGECLASS
winvm-clone-a-cloudsys   Bound    d-xxxxxxxxxxxxxxxxxxxx   128Gi      alicloud-disk-topology-alltype
```

Pod 日志显示推导出的卡与窗口大小（**不需要您手写 BDF**）：

```
GPU[0] bdf=0000:ed:00.0 group=14 driver=vfio-pci
pci-hole64-size=256GiB (NGPU=1)
disk: /dev/cloudsys (137438953472 bytes)
QEMU pid=29 vm=clone-a
```

等约 1 分钟后验证虚拟机内的 GPU：

```bash
kubectl -n <NAMESPACE> exec winvm-clone-a -- \
  curl -s 'http://127.0.0.1:15000/?cmd=nvidia-smi'
```

输出应列出直通进来的卡，`Driver-Model` 为 `WDDM`：

```
| NVIDIA-SMI 621.47    KMD Version: 621.47    CUDA UMD Version: 13.5 |
|   0  NVIDIA RTX PRO 5000 72GB...  WDDM  |   00000000:00:08.0 Off |
| 30%   30C    P8             16W /  350W |     142MiB /  73415MiB |
```

桌面连接：用 RDP 客户端连 Pod IP 的 13389 端口（虚拟机内需已开启远程桌面并设置账号密码）。
也可以直接截屏查看：

```bash
kubectl -n <NAMESPACE> exec winvm-clone-a -- \
  bash -c 'VM_NAME=clone-a python3 /opt/winvm/winvm-qmp.py shot desktop'
```

**失败怎么办**：

- Pod Pending：见 FAQ-5。
- PVC 不 Bound：见 FAQ-5。
- QEMU 报 BAR 相关错误：见 FAQ-2 与「一台虚拟机直通多张 GPU」的窗口说明。
- 容器内 `/dev/kvm` 或 `/dev/vfio` 报 EPERM：见 FAQ-3。
- `nvidia-smi` 无输出：确认母盘驱动为 WDDM，且卡已直通（Pod 日志有 `GPU[0]`）。

**回收验证**：删除 Pod，确认云盘一起消失。

```bash
kubectl -n <NAMESPACE> delete pod winvm-clone-a
kubectl -n <NAMESPACE> get pvc          # winvm-clone-a-cloudsys 应消失
```

如需在云侧确认，用云盘 ID 查询，应返回空列表（`TotalCount=0`）。
