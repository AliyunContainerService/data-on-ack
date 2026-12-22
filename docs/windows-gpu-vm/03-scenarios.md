---
sidebar_position: 3
title: 分场景详解
---

## 分场景详解


本节每个小节自包含，按「需求与步骤对照」表选择性阅读。所有场景共用同一个启动脚本 `scripts/launch-winvm.sh`，
差别只在环境变量与资源申请数量。

### 启动脚本参数总表

| 变量 | 默认值 | 含义 | 改错的后果 |
| --- | --- | --- | --- |
| `VM_NAME` | Pod 的 hostname | 虚拟机名，决定工作目录、QMP socket、日志名 | 同节点多 VM 重名会互相覆盖固件变量 |
| `INSTANCE_INDEX` | `0` | 实例序号，端口与 MAC 按它错开 | 多 VM 用同一序号且共享网络时端口冲突 |
| `GPU_BDF` | 由设备插件注入 | 逗号分隔的 GPU PCI 地址 | 手写会与调度结果不一致，导致串卡 |
| `VFIO_GROUPS` | 由设备插件注入 | 逗号分隔的 IOMMU 组号 | 缺省时脚本从 sysfs 推导，一般不用填；**组号跨重启会变，不要写死**（见「GPU 可靠性」） |
| `VCPUS` | `16` | vCPU 数 | 超过节点可分配量则 Pod Pending |
| `MEM_GIB` | `32` | 内存 GiB | 直通需要锁定全部内存，节点内存不足会失败 |
| `DISKS` | `/dev/cloudsys` | 逗号分隔块设备，第一个是系统盘 | 路径与 `volumeDevices` 不一致会报磁盘不存在 |
| `DISK_FMT` | `raw` | 磁盘格式 | 云盘块设备用 `raw`；qcow2 文件用 `qcow2` |
| `RDP_PORT_BASE` | `13389` | RDP 端口基数 | 实际端口 = 基数 + 序号 × `PORT_STEP` |
| `EXEC_PORT_BASE` | `15000` | 虚拟机命令服务端口基数 | 映射虚拟机内 5000 |
| `VNC_PORT_BASE` | `15900` | VNC 端口基数 | 映射虚拟机内 5900 |
| `PORT_STEP` | `10` | 端口步长 | 设 0 会让多 VM 端口相同 |
| `MAC` | 按序号生成 | 网卡 MAC | 同一二层网络内重复会冲突 |
| `WORK_ROOT` | `/work` | 工作根目录 | 需与 Pod 的挂载点一致 |
| `OVMF_CODE` | `/usr/share/OVMF/OVMF_CODE_4M.fd` | UEFI 固件 | 路径不存在则 QEMU 启动失败 |
| `OVMF_VARS_SRC` | `<WORK_ROOT>/OVMF_VARS.fd` | 固件变量模板 | 模板缺 Windows 启动项会进不了系统 |
| `PCI_HOLE64_GIB` | 按卡数自动 | 64 位 MMIO 窗口 GiB | 太小则虚拟机内 BAR 分配失败 |
| `BOOT_TIMING` | `0` | 置 `1` 记录启动分段计时 | 不影响功能 |
| `EXEC_READY_WAIT` | `300` | 等待命令服务就绪秒数 | 太小会记不到 T1 |
| `SHUTDOWN_WAIT` | `90` | QMP 关机后等待秒数 | 太小会过早升级到 SIGTERM |
| `SHUTDOWN_MARGIN` | `30` | SIGTERM→SIGKILL 的升级余量秒数 | 宽限期 = `SHUTDOWN_WAIT`+`SHUTDOWN_MARGIN`（默认 120），用 `launch-winvm.sh --print-grace` 只读查看 |
| `EXTRA_QEMU_ARGS` | 空 | 追加原生 QEMU 参数 | 语法错误会导致 QEMU 启动失败 |

也可以用 `scripts/winvm-mkpod.sh` 直接生成 Pod YAML，避免手改：

```bash
bash scripts/winvm-mkpod.sh --name winvm-a    --gpus 1 --index 0 --node <NODE_NAME> --image <IMAGE> > winvm-a.yaml
bash scripts/winvm-mkpod.sh --name winvm-2gpu --gpus 2            --node <NODE_NAME> --image <IMAGE> > winvm-2gpu.yaml
bash scripts/winvm-mkpod.sh --name winvm-nogpu --gpus 0           --node <NODE_NAME> --image <IMAGE> > winvm-nogpu.yaml
bash scripts/winvm-mkpod.sh --name winvm-b    --gpus 1 --index 1  --node <NODE_NAME> --image <IMAGE> > winvm-b.yaml
```

生成器参数：`--name`（必填）、`--node`（必填，节点 hostname，`kubectl get nodes` 查，也可用环境变量 `NODE_NAME`）、
`--image`（必填，VM 容器镜像，也可用 `WINVM_IMAGE`）、`--gpus`、`--index`、`--vcpus`、`--mem`、
`--disk clone|pvc|blank`、`--snapshot`、`--pvc`、`--size`、`--sc`、`--ns`、`--resource`、
`--pull-secret`（可选，私有仓库凭证名，公开镜像不需要）、`--work-dir`（默认 `/var/lib/winvm`）、
`--grace`（可选，默认向 `launch-winvm.sh --print-grace` 取 `SHUTDOWN_WAIT+SHUTDOWN_MARGIN`=120；**≤`SHUTDOWN_WAIT` 会被拒绝**）。
`--disk blank` 生成空盘（用于自行安装系统），`--disk pvc` 使用已有 PVC（盘不随 Pod 删除）。

### 场景一：一台虚拟机直通多张 GPU（按需）

**目的**：让同一个 Windows 里能用多张卡，例如并行跑多个各自指定 GPU 的任务。

**是否需要做**：仅多卡场景需要。单卡用户跳过。

**前置**：快速开始已完成；节点上已预绑至少 2 张卡（步骤二的列表里写多个 BDF）。

**操作**：把 Pod 的资源申请改成 2（或更多），其余不变。

```bash
bash scripts/winvm-mkpod.sh --name winvm-2gpu --gpus 2 --node <NODE_NAME> --image <IMAGE> > winvm-2gpu.yaml
kubectl apply -f winvm-2gpu.yaml
```

关键参数与约束：

| 项 | 说明 | 取值建议 |
| --- | --- | --- |
| `resources.limits["vfio-dp/gpu"]` | 申请的卡数 | 不超过节点上报数量 |
| `PCI_HOLE64_GIB` | 64 位 MMIO 窗口 | 留空让脚本自动算 |
| 每张卡的 BAR1 大小 | 决定窗口需求 | 用 `lspci -s <BDF> -vv \| grep Region` 查看 |

窗口取值规则：不小于 256 GiB，且不小于「卡数 × 256 GiB」的最小 2 的幂。
参考机型每张卡 BAR1 为 128 GiB，因此：

| 卡数 | pci-hole64-size |
| --- | --- |
| 1 | 256 GiB |
| 2 | 512 GiB |
| 3 | 1024 GiB |
| 4 | 1024 GiB |

**预期结果**：Pod 日志出现两行 `GPU[i]` 与放大后的窗口：

```
GPU[0] bdf=0000:d7:00.0 group=39 driver=vfio-pci
GPU[1] bdf=0000:ed:00.0 group=14 driver=vfio-pci
pci-hole64-size=512GiB (NGPU=2)
```

虚拟机内应看到两张卡，PCI 地址不同：

```
GPU 0: NVIDIA RTX PRO 5000 72GB Blackwell (UUID: GPU-xxxxxxxx-...)
GPU 1: NVIDIA RTX PRO 5000 72GB Blackwell (UUID: GPU-yyyyyyyy-...)
index, pci.bus_id
0, 00000000:00:08.0
1, 00000000:00:09.0
```

> **注意**
> 多卡直通可用，但**不代表单个基准会更快**。参考环境用 Heaven 跑分时，只有第一张卡在渲染，
> 第二张卡利用率全程为 0。详见「结果验证与实测数据」。

**失败怎么办**：虚拟机内只看到一张卡时，先等 30 到 60 秒（驱动仍在初始化），再确认设备状态：

```bash
# 在虚拟机内执行
powershell -c "Get-CimInstance Win32_VideoController | Select Name,PNPDeviceID,Status"
```

两条 NVIDIA 记录且 `Status=OK` 即设备已就绪。若 QEMU 报 BAR 相关错误，按上表放大窗口。

### 场景二：同节点运行多台虚拟机（按需）

**图 4：多卡与多虚拟机拓扑。** 这张图说明同一节点上多台虚拟机各占一张卡、以及一台虚拟机直通两张卡时的资源归属。

```mermaid
flowchart TB
  subgraph N["同一个 GPU 裸金属节点"]
    subgraph P1["Pod A"]
      VA["您的 Windows 虚拟机 A<br/>独立系统盘 / 端口 / MAC / 固件变量"]
    end
    subgraph P2["Pod B"]
      VB["您的 Windows 虚拟机 B<br/>独立系统盘 / 端口 / MAC / 固件变量"]
    end
    subgraph P3["Pod C（多卡场景）"]
      VC["您的 Windows 虚拟机 C<br/>一个系统盘，两张卡"]
    end
    G1["GPU 1"]
    G2["GPU 2"]
    G3["GPU 3"]
    G4["GPU 4"]
    D1["云盘 A"]
    D2["云盘 B"]
    D3["云盘 C"]
  end
  SNAP["同一个母盘快照"]
  SNAP ==> D1
  SNAP ==> D2
  SNAP ==> D3
  D1 ==> VA
  D2 ==> VB
  D3 ==> VC
  G1 ==> VA
  G2 ==> VB
  G3 ==> VC
  G4 ==> VC
  NOTE["约束：各虚拟机看到不同的物理卡（UUID 互不相同）<br/>多卡时 64 位 MMIO 窗口必须随卡数放大"]
  VC --- NOTE

  classDef gpu fill:#E8F0FE,stroke:#1A73E8,color:#111111
  classDef disk fill:#FFF4E5,stroke:#E8710A,color:#111111
  classDef vm fill:#F3E8FD,stroke:#8430CE,color:#111111
  classDef note fill:#FEF7E0,stroke:#B06000,color:#111111
  class G1,G2,G3,G4 gpu
  class D1,D2,D3,SNAP disk
  class VA,VB,VC vm
  class NOTE note
```

**目的**：把一个节点的多个 GPU 分给多台互相隔离的 Windows。

**是否需要做**：仅多 VM 场景需要。

**前置**：节点已预绑多张卡；每台虚拟机需要各自的系统盘。

**操作**：每台一个 Pod，用不同 `--name` 与 `--index`。

```bash
bash scripts/winvm-mkpod.sh --name winvm-a --gpus 1 --index 0 --node <NODE_NAME> --image <IMAGE> > winvm-a.yaml
bash scripts/winvm-mkpod.sh --name winvm-b --gpus 1 --index 1 --node <NODE_NAME> --image <IMAGE> > winvm-b.yaml
kubectl apply -f winvm-a.yaml -f winvm-b.yaml
```

每台虚拟机需要独立的资源与实现方式：

| 资源 | 怎么做到独立 |
| --- | --- |
| 系统盘 | 每个 Pod 一个通用临时卷，各自从同一快照克隆 |
| UEFI 固件变量 | 脚本按 `VM_NAME` 在 `<WORK_ROOT>/<VM_NAME>/OVMF_VARS.fd` 各存一份 |
| QMP socket | `/run/<VM_NAME>/qmp.sock`，容器内路径天然隔离 |
| MAC 与端口 | 由 `INSTANCE_INDEX` 错开 |
| 虚拟机名与日志 | `VM_NAME` |

> **说明**
> 默认每个 Pod 有独立网络命名空间，端口其实不会冲突。但只要使用 `hostNetwork: true`，
> 或多个 QEMU 共享同一网络命名空间，端口就必须错开。脚本默认错开，避免这一类问题。

**预期结果**：两个 Pod 分到不同的卡，插件日志可核对：

```
{"msg":"allocate ok","bdfs":["0001:04:00.0"],"groups":["295"],"deviceSpecs":3}
{"msg":"allocate ok","bdfs":["0000:96:00.0"],"groups":["68"],"deviceSpecs":3}
```

两台虚拟机内 `nvidia-smi -L` 的 UUID 不同；端口分别落在 13389/15000/15900 与 13399/15010/15910。

**失败怎么办**：第二个 Pod Pending 通常是卡数不够，用 `kubectl describe pod` 看事件里的资源不足提示。
两台看到同一张卡说明手写了 `GPU_BDF`，删掉该环境变量让插件注入。

### 场景三：系统盘从快照克隆，随 Pod 生灭（按需）

**图 5：云盘克隆生命周期。** 这张图说明克隆盘怎么产生、怎么挂给虚拟机，以及删 Pod 时盘为什么会被一起删除。

```mermaid
sequenceDiagram
  autonumber
  participant U as 您
  participant K as Kubernetes
  participant C as 云盘 CSI
  participant D as 新云盘
  participant V as 您的 Windows 虚拟机
  U->>K: 创建 Pod（内含临时卷模板，dataSource 指向快照）
  K->>K: 生成 PVC，名字=Pod名-卷名，属主指向 Pod
  K->>C: 请求 provisioning
  C->>D: 从快照克隆出一块新盘
  Note over C,D: 实测：PVC 出现到 Bound 约 2 秒
  C-->>K: PVC Bound
  K->>V: 挂为块设备并启动虚拟机
  Note over K,V: 实测：Bound 到容器启动约 3 秒<br/>冷盘首启约 74 秒，预热后约 22 秒
  U->>K: 删除 Pod
  K-->>K: 级联删除 PVC（属主已消失）
  K->>C: 回收 PV
  C-->>D: 删除云盘（回收策略 Delete）
  Note over U,D: 删 Pod 会连带删盘，盘内数据不保留<br/>实测：PVC 约 0.1 秒消失，云盘约 7 秒删除
```

**目的**：让多台虚拟机共用一个母盘快照，各自拿到独立的新盘；任务结束后盘自动删除，不留计费资源。

**是否需要做**：需要批量、快速、可回收的环境时必做。只跑一台长期使用的虚拟机可以改用普通 PVC。

**前置**：步骤四的快照 `readyToUse=true`。

**操作**：在 Pod 里写通用临时卷。

```yaml
volumes:
- name: cloudsys
  ephemeral:
    volumeClaimTemplate:
      spec:
        accessModes: ["ReadWriteOnce"]
        volumeMode: Block
        storageClassName: alicloud-disk-topology-alltype
        resources:
          requests:
            storage: 128Gi
        dataSource:
          name: <SNAPSHOT_NAME>
          kind: VolumeSnapshot
          apiGroup: snapshot.storage.k8s.io
```

容器侧用块设备方式消费：

```yaml
    volumeDevices:
    - {name: cloudsys, devicePath: /dev/cloudsys}
```

参数说明：

| 字段 | 含义 | 取值建议 | 改错的后果 |
| --- | --- | --- | --- |
| `ephemeral.volumeClaimTemplate` | 随 Pod 生灭的卷模板 | 需要自动回收就用它 | 用普通 PVC 则盘不会自动删 |
| `storageClassName` | 存储类 | 云盘类，`Delete` + `WaitForFirstConsumer` | `Retain` 残留计费；立即绑定可能跨可用区 |
| `resources.requests.storage` | 新盘容量 | 不小于快照 `restoreSize` | 小于则 provisioning 失败 |
| `dataSource.kind` | 克隆来源类型 | 必须 `VolumeSnapshot` | 写 `PersistentVolumeClaim` 会报不支持克隆 |
| `volumeMode` | 卷模式 | `Block` | `Filesystem` 会多一层文件系统开销 |

**预期结果**：PVC 名字固定为 `<Pod名>-<卷名>`，属主指向 Pod：

```bash
kubectl -n <NAMESPACE> get pvc <POD_NAME>-cloudsys -o jsonpath='{.metadata.ownerReferences[0].kind}{" "}{.spec.dataSource.kind}{" "}{.spec.volumeMode}{"\n"}'
# 期望输出：Pod VolumeSnapshot Block
```

删除 Pod 后，PVC 与云盘依次消失（实测耗时见「结果验证与实测数据」）。

> **警告**
> 删 Pod 会连带删除克隆盘，盘内数据不保留。需要保留用户数据时改用普通 PVC，或把数据放到独立的数据盘上。

**失败怎么办**：见 FAQ-5。若希望盘不随 Pod 删除，把 `ephemeral` 换成
`persistentVolumeClaim: {claimName: <您的PVC>}`，并自行管理生命周期。

### 场景四：用 E2B 与 envd 驱动虚拟机（按需）

**图 6：E2B 与 envd 调用时序。** 这张图说明认领、执行、取样、取产物分别调用哪个接口，以及 envd 所在的位置。

```mermaid
sequenceDiagram
  autonumber
  participant U as 您的自动化程序
  participant M as 沙箱管理服务
  participant G as 沙箱网关
  participant E as envd（沙箱容器内）
  participant W as 您的 Windows 虚拟机
  U->>M: POST /sandboxes（指定模板）
  M->>E: 就绪探测与 /init（注入访问令牌）
  M-->>U: 201 返回沙箱 ID 与访问令牌
  U->>G: process.Process/Start（带沙箱 ID 与令牌）
  G->>E: 路由到该沙箱
  E->>W: 下发命令 / 通过 QMP 操作桌面
  W-->>E: 命令输出、桌面截图
  E-->>U: stdout 与退出码
  U->>G: 运行期间轮询 GPU 指标
  G->>E: 转发
  E->>W: 查询利用率 / 显存 / 功耗
  U->>G: GET /files 取产物
  G->>E: 转发
  E-->>U: 成绩页、截图、采样数据
  Note over E,W: envd 在容器内执行 Linux 命令；<br/>操作 Windows 要经端口转发或 QMP
```

**目的**：用程序完成认领、下发命令、取样、取产物，替代人工点击。

**是否需要做**：仅自动化场景需要。人工用远程桌面即可跳过。

**前置**：快速开始已完成；集群已安装 OpenKruise 与 Kruise Agents 沙箱控制面。各组件的来源与安装方式如下
（官方安装文档：[openkruise.io/kruiseagents/installation](https://openkruise.io/kruiseagents/installation)）：

| 组件 | 作用 | 安装来源 |
| --- | --- | --- |
| OpenKruise（`kruise`） | 提供基础控制器与 CRD | Helm chart `openkruise/kruise` |
| `agents-sandbox-controller` | 管理 SandboxSet/Sandbox，按 `spec.runtimes` 注入 sidecar | Helm chart `openkruise/kruise-agents-sandbox-controller` |
| `agents-sandbox-manager` | E2B 兼容 API（认领、API Key），内置 `sandbox-gateway` | Helm chart `openkruise/kruise-agents-sandbox-manager` |
| `agent-runtime` | 沙箱 Pod 内的 envd 数据面 sidecar | **无需单独安装**，由 controller 自动注入 |

安装命令（要求 Kubernetes ≥ 1.24、Helm ≥ 3.5；**先装 controller 再装 manager**；
参考环境 manager 用 0.6.0，controller 建议同版本，命令以 0.6.0 为例，其他版本按官方文档选择）：

```bash
helm repo add openkruise https://openkruise.github.io/charts/
helm repo update

# 1. OpenKruise 基础（已装可跳过）
helm install kruise openkruise/kruise --version 1.9.0

# 2. 沙箱控制器（先装）
kubectl create namespace sandbox-system
helm install agents-sandbox-controller openkruise/kruise-agents-sandbox-controller \
  -n sandbox-system --version 0.6.0

# 3. 沙箱管理服务（后装，内置 sandbox-gateway）
helm install agents-sandbox-manager openkruise/kruise-agents-sandbox-manager \
  -n sandbox-system --version 0.6.0
```

下文以命名空间 `sandbox-system` 为例，可按需替换。该场景是可选扩展，不做也能跑快速开始与单卡/多卡/多 VM。

**操作**：

1. 确认控制面就绪，并建立访问通道。测试环境用端口转发即可，不必申请负载均衡。

    ```bash
    kubectl -n sandbox-system get pods
    kubectl -n sandbox-system port-forward svc/sandbox-manager 18788:8080 &
    kubectl -n sandbox-system port-forward svc/sandbox-gateway 18789:7788 &
    ```

2. 创建团队 API Key。`<NAMESPACE>` 对应的团队命名空间需已存在。

    ```bash
    export E2B_ADMIN_KEY=$(kubectl -n sandbox-system get secret agents-sandbox-manager-runtime-config \
      -o jsonpath='{.data.E2B_ADMIN_KEY}' | base64 -d)
    curl -s -X POST -H "X-API-KEY: ${E2B_ADMIN_KEY}" -H 'Content-Type: application/json' \
      -d '{"name":"winvm-key","teamName":"<NAMESPACE>"}' http://127.0.0.1:18788/api-keys
    ```

    返回中的 `key` 即团队 API Key，只出现一次，请妥善保存。

3. 池化虚拟机。`manifests/sandboxset-single-gpu.yaml` 与前面的 Pod 有两处不同：`spec.runtimes` 增加 `agent-runtime`
   以注入 envd；`VM_NAME` 不写死，缺省取 Pod 名。

    ```bash
    kubectl apply -f manifests/sandboxset-single-gpu.yaml
    kubectl -n <NAMESPACE> get sandboxes,pods -l app=winvm
    ```

    Pod 显示 `2/2 Running` 表示 envd 已注入。

4. 认领并操作。

    ```bash
    export E2B_MANAGER=http://127.0.0.1:18788 E2B_GATEWAY=http://127.0.0.1:18789
    export E2B_API_KEY=<E2B_API_KEY>
    python3 scripts/winvm-e2b.py claim --template winvm --timeout 7200
    export E2B_SANDBOX_ID=<SANDBOX_ID> E2B_ENVD_TOKEN=<TOKEN>
    python3 scripts/winvm-e2b.py exec  -- "hostname; whoami"        # 在沙箱容器内执行
    python3 scripts/winvm-e2b.py guest -- "nvidia-smi -L"           # 在 Windows 内执行
    python3 scripts/winvm-e2b.py shot  --name desktop               # QMP 截屏
    python3 scripts/winvm-e2b.py get   --path /work/<POD_NAME>/desktop.ppm --out desktop.ppm
    python3 scripts/winvm-e2b.py put   --local ./script.sh --path /tmp/script.sh
    python3 scripts/winvm-e2b.py delete --id <SANDBOX_ID>
    ```

参数说明：

| 参数 / 变量 | 含义 | 取值建议 |
| --- | --- | --- |
| `--template` | SandboxSet 名 | 与 YAML 中 `metadata.name` 一致 |
| `--timeout` | 沙箱存活秒数 | 按任务时长设置，可用 `timeout` 子命令续期 |
| `E2B_MANAGER` / `E2B_GATEWAY` | 控制面与数据面地址 | 端口转发地址；生产用 Ingress 域名 |
| `--user` | envd 执行身份 | 默认 `root`，需要访问 QMP socket 时保持 root |
| `WINVM_EXEC_PORT` | 虚拟机命令服务映射端口 | 与 `INSTANCE_INDEX` 对应的实际端口一致 |

**预期结果**：认领返回 `HTTP 201`，包含沙箱 ID、访问令牌与认领到的 Pod：

```
HTTP 201
{
  "sandboxID": "xxxxxxxxxxxx",
  "envdVersion": "0.2.10",
  "envdAccessToken": "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx",
  "metadata": {"e2b.agents.kruise.io/sandbox-resource": "<NAMESPACE>/<POD_NAME>"},
  "state": "running"
}
```

`guest` 子命令返回虚拟机内的真实输出，末尾 `rc=0` 表示命令成功。

**失败怎么办**：

- 认领超时：确认 SandboxSet 有可用副本（`replicas` 大于 0），且 Pod 已 `2/2 Running`。
- 连接被拒绝：端口转发进程可能已退出，重新建立。
- `guest` 返回上一条命令的旧输出：随附命令服务已用 GUID 唯一临时文件，正常不会出现；若出现多为母盘内是早期版本，更新 `guest-exec-server.ps1`。见 FAQ-8。
- `/files` 报缺少 username：客户端已带该参数；自行实现接口时需带 `username`。

### 场景五：跑一次 3D 基准并取回成绩（可选）

**目的**：验证 GPU 在虚拟机内真的参与渲染，并留下可核对的成绩与截图。

**前置**：场景四已完成，虚拟机内已安装基准程序。

**操作**：

```bash
python3 scripts/winvm-bench.py --out-dir ./out --tag 1gpu
```

脚本会依次：核对 GPU、经 `/files` 上传采样脚本、启动基准、运行期间每 3 秒采样 GPU 指标、
结束后经 `/files` 取回采样数据与截图。全过程只走 envd 接口。

参数说明：

| 参数 | 含义 | 取值建议 |
| --- | --- | --- |
| `--duration` | 观察时长秒数 | 默认 270，基准约需 4 到 5 分钟 |
| `--launcher-click` | 启动器 RUN 按钮坐标 | 默认 `922 531`，分辨率 1280x800 |
| `--bench-click` | 运行窗口 Benchmark 按钮坐标 | 默认 `54 41` |
| `--skip-launch` / `--skip-run` | 复用已打开的启动器或运行窗口 | 二次跑分时使用 |

**预期结果**：输出目录里得到 `bench-gpu-util-<tag>.csv`、若干 `bench-<tag>-<名称>.ppm` 截图与 `bench-<tag>.json`。
基准结束后可在成绩对话框点 Save 生成 HTML 成绩页，再取回：

```bash
python3 scripts/winvm-e2b.py qmp -- click 955 637     # Save
python3 scripts/winvm-e2b.py qmp -- click 757 608     # 确认保存
python3 scripts/winvm-e2b.py guest -- 'dir C:\Users\<您的用户名>\*.html /b'
```

**失败怎么办**：截图里没有出现成绩对话框，说明观察时长不够或按钮坐标不匹配，
先截屏确认界面再调整坐标。采样 CSV 为空时检查 `WINVM_EXEC_PORT` 是否指向正确实例。

> **说明**
> 参考环境使用 Unigine Heaven Benchmark 4.0 Basic Edition：官方免费版本，不需要 license key，Direct3D11 渲染。
> 3DMark 的免费版（Demo）与基于 Unreal Engine 的免费基准均通过 Steam 分发，需要账号；
> 3DMark 独立安装包需要付费 license key。这些属于可选扩展，不影响本方案的能力。
