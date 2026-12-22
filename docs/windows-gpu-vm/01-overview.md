---
sidebar_position: 1
title: 概述与准备
---

## 概述与准备

本文介绍如何在容器服务 Kubernetes 版（ACK）的 GPU 裸金属节点上，把整张 NVIDIA GPU 直通给运行在容器中的
Windows 虚拟机，并让虚拟机的系统盘来自云盘快照克隆、随 Pod 创建和删除自动生灭。

## 概述


### 您可以得到什么

- 一台可以用远程桌面连接的 Windows 虚拟机。虚拟机内执行 `nvidia-smi` 能看到真实的 NVIDIA GPU，
  桌面合成与 3D 应用使用 GPU 硬件加速。
- 一台虚拟机可以直通多张 GPU；同一个节点也可以同时运行多台各占一张卡的虚拟机，互不干扰。
- 虚拟机的系统盘由云盘快照克隆而来。创建 Pod 时自动克隆一块新云盘，删除 Pod 时该云盘自动删除。
- 虚拟机可以被 E2B 接口认领，被 envd 接口远程执行命令、读写文件，便于接入自动化流程。
- GPU 资源由 Kubernetes 调度器分配，业务 Pod 不需要 `privileged: true`。

### 适用场景

- 需要在云上交付带 GPU 的 Windows 桌面，用于 CAD、渲染、图形设计类软件。
- 需要按任务快速拉起多台干净的 Windows 环境，任务结束后自动回收，不留云盘。
- 需要用程序而不是人工点击来驱动 Windows 内的安装、跑分、取结果。

### 不适用场景

- 非裸金属的 GPU 实例。GPU 直通依赖 IOMMU 与设备独占，普通虚拟化实例不具备条件。
- 只需要 Linux 容器内的 GPU 计算。这种场景直接使用 `nvidia.com/gpu` 即可，不需要本文的方案。
- 需要 vGPU 切分（一张卡给多个虚拟机分时共享）。本文是整卡直通，不做切分。

## 方案架构


一台虚拟机涉及三层：Kubernetes 负责分配 GPU 资源，容器内的 QEMU 负责运行虚拟机，
vfio-pci 负责把 GPU 交给虚拟机独占。

**图 1：总体架构。** 这张图说明 GPU 与云盘分别经过哪条路径进入您的 Windows 虚拟机。

```mermaid
flowchart TB
  subgraph L1["控制面"]
    CR["沙箱编排对象"]
    SCH["调度器"]
    DP["设备插件<br/>上报可直通卡数"]
    CSI["云盘 CSI"]
  end
  subgraph L2["容器层（非特权 Pod）"]
    QEMU["QEMU + UEFI 固件"]
    LAUNCH["通用启动脚本"]
  end
  subgraph L3["guest 层（您的 Windows 虚拟机）"]
    DRV["NVIDIA 驱动（WDDM）"]
    APP["桌面 / 3D 应用"]
  end
  GPU["物理 GPU<br/>已绑 vfio-pci"]
  DISK["云盘<br/>由快照克隆"]

  CR --> SCH
  SCH -->|"分配 N 张卡"| DP
  DP -->|"注入设备节点与变量"| LAUNCH
  LAUNCH --> QEMU
  CSI ==>|"克隆并挂为块设备"| DISK
  DISK ==>|"系统盘 C:"| DRV
  GPU ==>|"整卡直通"| QEMU
  QEMU --> DRV
  DRV --> APP

  classDef cp fill:#F1F3F4,stroke:#5F6368,color:#111111
  classDef pod fill:#E6F4EA,stroke:#137333,color:#111111
  classDef vm fill:#F3E8FD,stroke:#8430CE,color:#111111
  classDef gpu fill:#E8F0FE,stroke:#1A73E8,color:#111111
  classDef disk fill:#FFF4E5,stroke:#E8710A,color:#111111
  class CR,SCH,DP,CSI cp
  class QEMU,LAUNCH pod
  class DRV,APP vm
  class GPU gpu
  class DISK disk
```

图例（全文统一）：蓝色为 GPU，橙色为云盘或快照，绿色为容器层，紫色为虚拟机内部，灰色为控制面，红色为风险或不可用状态，黄色为约束与说明。细箭头表示控制流，粗箭头表示数据流，虚线或标注「删除」表示生命周期回收。

设备插件把「用哪张卡」告诉 Pod，Pod 内的启动脚本据此拼出 QEMU 参数；
云盘 CSI 把克隆出的云盘挂成块设备，作为虚拟机的系统盘。

术语速查：

| 术语 | 一句话解释 |
| --- | --- |
| VFIO | Linux 内核提供的设备直通框架，让用户态程序（QEMU）安全独占一个 PCI 设备。 |
| IOMMU group | 硬件上必须一起直通的最小设备集合。组内只有目标 GPU 时，直通最干净。 |
| 设备插件（device plugin） | 向 kubelet 上报自定义资源、并在分配时把设备节点交给容器的组件。 |
| 通用临时卷（Generic Ephemeral Volume） | 写在 Pod 里的卷模板，随 Pod 创建 PVC、随 Pod 删除 PVC。 |
| WDDM | Windows 的图形驱动模型。桌面与 3D 加速需要它；TCC 是纯计算模型，不能加速桌面。 |
| envd | 沙箱内的执行代理，提供命令执行与文件读写接口。 |

## 需要准备什么


### 环境要求

| 项目 | 要求 | 不满足的后果 |
| --- | --- | --- |
| ACK 集群 | 建议 v1.28 及以上 | 低版本可能缺少通用临时卷或快照相关能力 |
| GPU 节点 | **裸金属**实例（ECS `ebm` 系列） | 非裸金属无法直通 |
| IOMMU | BIOS 开启 VT-d / AMD-Vi，操作系统已生效 | 无法直通，预检会报 FAIL |
| IOMMU group | 每张直通卡独占一个 group | 组内有其他设备时需一起处理，见 FAQ-2 |
| KVM | `/dev/kvm` 存在且可读写 | QEMU 无法使用硬件加速 |
| VFIO 模块 | `vfio`、`vfio_pci`、`vfio_iommu_type1` 已加载 | 直通失败 |
| 云盘 CSI | 已安装 `csi-plugin` 与 `csi-provisioner` | 无法创建云盘 |
| 快照组件 | 已安装快照 CRD 与 `snapshot-controller`，有 VolumeSnapshotClass | 无法克隆系统盘 |
| StorageClass | 云盘类型，`reclaimPolicy=Delete`，建议 `WaitForFirstConsumer` | `Retain` 会残留云盘计费；立即绑定可能跨可用区 |
| 可用区 | 云盘、快照与节点在同一可用区 | Pod 一直 Pending |
| 权限 | 节点 root、集群管理员、一次节点重启窗口 | 无法完成开机预绑 |

参考环境（本文实测数据来源）：控制面 API Server v1.37.2-aliyun.1，节点 kubelet v1.37.1-aliyun.1（两者不同，分开看）；节点机型 `ecs.ebmgn9gc.64xlarge`，
8 张 NVIDIA RTX PRO 5000 72GB Blackwell，256 vCPU，1510 GiB 内存，Alibaba Cloud Linux 4，内核 6.6.102；
Windows 11 + NVIDIA 621.47（WDDM；Windows 具体构建号未实测，以您自备母盘为准）；系统盘 128 GiB ESSD。

### 自备物料与占位符

本文命令中的 `<...>` 是占位符，请按下表替换。所有命令替换后可直接复制执行。

| 占位符 | 含义 | 怎么获取 |
| --- | --- | --- |
| `<NAMESPACE>` | 工作命名空间 | 自行创建，例如 `kubectl create ns gpu-win-test`。本文示例用 `gpu-win-test` |
| `<NODE_NAME>` | 目标节点名 | `kubectl get nodes`，形如 `cn-<地域>.<内网IP>` |
| `<IMAGE>` | 虚拟机容器镜像 | 用仓库 `windows-gpu-vm/image/Dockerfile` 构建，见下方「虚拟机镜像与 guest 命令服务」 |
| `<PULL_SECRET>` | 镜像拉取凭证 | `kubectl -n <NAMESPACE> create secret docker-registry <PULL_SECRET> --docker-server=... --docker-username=... --docker-password=...` |
| `<WORK_DIR>` | 节点上的工作目录 | 自行创建，例如 `/root/winvm`。用于存放母盘配套固件与各虚拟机独立文件 |
| `<DISK_ID>` | 母盘云盘 ID | ECS 控制台云盘列表，或 `aliyun ecs DescribeDisks`；写在静态 PV 的 `spec.csi.volumeHandle` |
| `<PV_NAME>` | 绑定母盘云盘的 PV 名 | `kubectl get pv` 查；母盘 PVC 的 `volumeName` 填它（不是云盘 ID） |
| `<SNAPSHOT_NAME>` | 母盘快照名 | 由步骤四创建，示例 `winvm-sys-snap` |
| `<BDF>` | GPU 的 PCI 地址 | 节点上 `lspci -Dnn \| grep -i nvidia`，形如 `0000:96:00.0` |
| `<E2B_API_KEY>` | E2B 团队 API Key | 见「用 E2B 与 envd 驱动虚拟机」 |
| `<SANDBOX_ID>` / `<TOKEN>` | 认领结果 | `winvm-e2b.py claim` 的输出 |
| `<POD_NAME>` | 虚拟机 Pod 名 | `kubectl -n <NAMESPACE> get pods -l app=winvm` |
| `<REGISTRY>` / `<TAG>` | 镜像仓库与标签 | 您的容器镜像服务地址与自定义标签 |

### 虚拟机镜像与 guest 命令服务

整条链路依赖两样东西，仓库 `windows-gpu-vm/image/` 都给了可直接构建/安装的来源：

1. **虚拟机容器镜像**（`<IMAGE>`）：内含 QEMU、UEFI 固件与操作虚拟机的工具。
   镜像内需要 `qemu-system-x86_64`（建议 8.0 及以上）、OVMF 固件（`OVMF_CODE_4M.fd` 与 `OVMF_VARS.fd`）、
   `python3`、`curl`，建议装 `socat`（消除 envd 的一条无害告警，见 FAQ-9）。
   用仓库提供的 `image/Dockerfile` 构建（已含上述组件并把 OVMF 软链到脚本默认路径）：

    ```bash
    cd windows-gpu-vm
    docker build -f image/Dockerfile -t <REGISTRY>/windows-kvm-base:<TAG> .
    docker push <REGISTRY>/windows-kvm-base:<TAG>
    ```

   构建上下文是**组件根目录** `windows-gpu-vm/`（脚本在 `scripts/` 下，Dockerfile 直接 `COPY scripts/...`，无需先拷贝）。
   无法直连 Docker Hub 时，用 `--build-arg BASE_IMAGE=<MIRROR>/library/alpine:3.20` 换成可访问的基础镜像。
   构建后做一次自检，确认固件与工具都在位（固件软链断了虚拟机会起不来）：

    ```bash
    docker run --rm --entrypoint sh <REGISTRY>/windows-kvm-base:<TAG> -c '
      for f in /usr/share/OVMF/OVMF_CODE.fd /usr/share/OVMF/OVMF_VARS.fd; do
        [ -e "$f" ] && echo "OK $f" || echo "MISSING $f";
      done
      qemu-system-x86_64 --version | head -1
      ls /opt/winvm'
    ```

   参考构建结果：QEMU 9.0.2、Python 3.12，两个 OVMF 固件文件均存在，`/opt/winvm/` 下有 `launch-winvm.sh` 与 `winvm-qmp.py`。

   镜像里**不含 Windows 母盘**，母盘通过云盘 PVC（推荐）或宿主目录提供。

2. **guest 命令服务**（Windows 虚拟机内监听 5000 的最小 HTTP 服务）：
   启动计时（T1）、`nvidia-smi` 验证、`winvm-e2b.py guest`、`winvm-bench.py` 都经它下发命令。
   没有它，容器侧无法判断虚拟机何时可执行命令，快速开始步骤六的 `curl ... ?cmd=nvidia-smi` 也拿不到 `rc=0`。
   仓库提供 `image/guest-exec-server.ps1`，在母盘里安装一次即可（注册为开机自启的计划任务）：

    ```powershell
    powershell -ExecutionPolicy Bypass -File C:\winvm\guest-exec-server.ps1 -Install
    ```

   接口契约：HTTP GET `/?cmd=<命令>`，返回命令 stdout，末行 `rc=<退出码>`。
   该服务无认证，只通过 QEMU 用户态网络的 hostfwd 暴露（仅该 Pod 可访问），不要把 guest 的 5000 端口桥接到公网。
   完整构建与母盘准备步骤见 `windows-gpu-vm/image/README.md`。

**母盘要求**：一块已安装 Windows 与 NVIDIA 驱动的云盘，驱动运行在 WDDM 模式；
已按 `image/README.md` 安装并启用 guest 命令服务；配套的 `OVMF_VARS.fd` 中已包含 Windows Boot Manager 启动项。
母盘放在节点的 `<WORK_DIR>` 下，或作为云盘通过 PVC 提供。Windows 授权请自行合规准备。

**脚本与源码获取**：

| 方式 | 位置 | 适合 |
| --- | --- | --- |
| 开源仓库 | `https://github.com/AliyunContainerService/data-on-ack` 的 `windows-gpu-vm/` 目录 | 需要长期维护、自行构建镜像 |
| 在线文档 | `https://aliyuncontainerservice.github.io/data-on-ack/docs/windows-gpu-vm/overview` | 只想照着做，图可直接看 |

克隆仓库并进入组件目录，后续命令均在该目录下执行：

```bash
git clone https://github.com/AliyunContainerService/data-on-ack.git
cd data-on-ack/windows-gpu-vm
```

仓库目录对应关系：`windows-gpu-vm/scripts/` 是脚本，`windows-gpu-vm/manifests/` 是 YAML，
`windows-gpu-vm/vfio-dp/` 是设备插件 Go 源码与 Dockerfile、Makefile，
`windows-gpu-vm/image/` 是虚拟机容器镜像 Dockerfile、guest 命令服务脚本与母盘准备说明。
本文中的 `launch-winvm.sh` 与 `gpu-recover.sh` 即仓库 `scripts/` 下的同名文件。

### 耗时参考

| 阶段 | 预计耗时 |
| --- | --- |
| 节点预检 | 5 分钟 |
| 节点准备（含一次重启） | 15 分钟 |
| 部署设备插件与存储对象 | 10 分钟 |
| 第一台虚拟机启动到可执行命令 | 22 到 74 秒（取决于云盘是否预热） |
| 母盘首次制作（装系统与驱动） | 1 到 2 小时，取决于网络 |

## 需求与步骤对照


先按下表确定您需要做哪些步骤，不需要的可以跳过。

| 您的需求 | 必做步骤 | 还需要看 | 可以跳过 |
| --- | --- | --- | --- |
| 跑一台单卡 Windows 虚拟机 | 一、二、三、四、五、六 | — | 多卡、多 VM、E2B、模式切换 |
| 一台虚拟机用多张卡 | 一 到 六（步骤二多写几个 BDF，步骤六申请多卡） | 「一台虚拟机直通多张 GPU」 | 多 VM、E2B |
| 同节点跑多台虚拟机 | 一 到 六 | 「同节点运行多台虚拟机」 | E2B |
| 多台虚拟机从同一快照快速拉起 | 一 到 六 | 「系统盘从快照克隆」 | E2B |
| 用程序自动化驱动虚拟机 | 一 到 六 | 「用 E2B 与 envd 驱动虚拟机」 | — |
| 一个节点同时跑 GPU 容器和虚拟机 | 一 到 六 | 「调度模式切换」中的模式 C | — |
| 降低 GPU 掉链风险 | 一 到 六 | 「GPU 可靠性」 | — |

> **说明**
> 「GPU 可靠性」一节的加固项已内置在本文脚本中，按快速开始做即默认生效。
> 该节额外提供故障判断与恢复手段，建议在上线前阅读。

