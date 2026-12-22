---
sidebar_position: 4
title: 设备插件、调度模式与环境预检
---

## 设备插件与调度模式切换


**图 7：三种调度模式与切换。** 这张图说明三种模式下节点标签、卡驱动、插件与可调度资源的对应关系，以及双向切换的关键动作。

```mermaid
flowchart LR
  subgraph A["模式 A：常规 GPU"]
    direction TB
    A1["节点标签 ack.node.gpu.schedule=default"]
    A2["全部 GPU 绑 nvidia"]
    A3["只跑 ACK 设备插件"]
    A4["可调度资源：nvidia.com/gpu"]
    A1 --> A2 --> A3 --> A4
  end
  subgraph B["模式 B：全直通"]
    direction TB
    B1["节点标签改为非 default"]
    B2["目标 GPU 绑 vfio-pci"]
    B3["只跑直通设备插件"]
    B4["可调度资源：vfio-dp/gpu"]
    B1 --> B2 --> B3 --> B4
  end
  subgraph C["模式 C：混合"]
    direction TB
    C1["节点标签保持 default"]
    C2["部分 nvidia + 部分 vfio-pci"]
    C3["两个插件共存（资源名不同）"]
    C4["两种资源都可调度"]
    C1 --> C2 --> C3 --> C4
  end
  SW["切换关键动作<br/>正向：cordon → 换绑 → 打直通标签 → 部署插件<br/>→ 改模式标签 → 核对数量 → uncordon<br/>回滚：关虚拟机 → 卡绑回 nvidia → 下线插件<br/>→ 标签恢复 default → 关预绑 → 核对 → uncordon"]
  A --- SW
  B --- SW
  C --- SW

  classDef cp fill:#F1F3F4,stroke:#5F6368,color:#111111
  classDef gpu fill:#E8F0FE,stroke:#1A73E8,color:#111111
  class A1,A2,A3,A4,B1,B2,B3,B4,C1,C2,C3,C4 cp
  classDef note fill:#FEF7E0,stroke:#B06000,color:#111111
  class SW note
```

**目的**：让您决定一个节点是只跑 GPU 容器、只跑虚拟机，还是两者都跑。

**是否需要做**：快速开始默认得到「只跑虚拟机」的效果。需要混合使用时读本节。

**前置**：设备插件已部署。

节点上有两种 GPU 用法，由两个不同的设备插件上报。它们的**资源名不同，因此可以在同一节点共存**。
直通插件用独立标签 `winvm-vfio=enabled` 选节点，不复用 ACK 的标签，切换模式时互不影响。

| 模式 | 节点标签 `ack.node.gpu.schedule` | 卡的驱动 | 运行的插件 | 可调度资源 | 适用场景 |
| --- | --- | --- | --- | --- | --- |
| A 常规 GPU | `default` | 全部 nvidia | 仅 ACK 插件 | `nvidia.com/gpu` | 只跑 GPU 容器 |
| B 全直通 | 非 `default`（如 `vfio-passthrough`） | 目标卡 vfio-pci | 仅直通插件 | `vfio-dp/gpu` | 节点专用于虚拟机 |
| C 混合 | 保持 `default` | 部分 nvidia + 部分 vfio-pci | 两个共存 | 两种都有 | 一个节点同时跑容器与虚拟机 |

### 从 A 切到 B 或 C

1. 跑预检，确认 IOMMU、vfio、KVM 通过。
2. `kubectl cordon <NODE_NAME>`，把该节点上使用 `nvidia.com/gpu` 的业务迁走（尊重 PDB）。
3. 把目标卡换绑到 vfio-pci。该卡当前无进程持有可运行时换绑；否则按步骤二走开机预绑。
4. 打标签并部署插件：

    ```bash
    kubectl label node <NODE_NAME> winvm-vfio=enabled --overwrite
    kubectl apply -f manifests/vfio-dp-daemonset.yaml
    ```

5. 选模式：

    ```bash
    # 模式 B：ACK 插件会自行退出该节点
    kubectl label node <NODE_NAME> ack.node.gpu.schedule=vfio-passthrough --overwrite
    # 模式 C：保持 default，两个插件共存
    kubectl label node <NODE_NAME> ack.node.gpu.schedule=default --overwrite
    ```

6. 核对资源数量与实际卡数一致：

    ```bash
    kubectl get node <NODE_NAME> -o json | \
      python3 -c "import json,sys;n=json.load(sys.stdin);print({k:v for k,v in n['status']['capacity'].items() if 'gpu' in k})"
    ```

    混合模式的参考输出（4 张直通 + 4 张容器）：

    ```
    {'nvidia.com/gpu': '4', 'vfio-dp/gpu': '4'}
    ```

7. `kubectl uncordon <NODE_NAME>`。

运行时换绑命令（**只在该卡无进程持有时使用**）：

```bash
BDF=<BDF>
# 先确认没有进程持有 NVIDIA 设备节点（匹配 /dev/nvidia0、/dev/nvidia1 等编号节点）
for p in /proc/[0-9]*; do ls -l $p/fd 2>/dev/null | grep -qE "/dev/nvidia[0-9]+" && echo "$p $(cat $p/comm)"; done
# 再复核：nvidia-smi 的 Processes 列、fuser 覆盖全部 NVIDIA 节点（含 nvidiactl/uvm）
nvidia-smi
fuser -v /dev/nvidia* 2>/dev/null
echo vfio-pci > /sys/bus/pci/devices/$BDF/driver_override
timeout 25 bash -c "echo $BDF > /sys/bus/pci/drivers/nvidia/unbind"
echo $BDF > /sys/bus/pci/drivers_probe
basename $(readlink /sys/bus/pci/devices/$BDF/driver)     # 期望 vfio-pci
```

> **警告**
> 上面 `for` 循环输出为空**不代表没人持卡**：它只匹配 `/dev/nvidia0/1/...` 这类编号节点，
> 不覆盖 `/dev/nvidiactl`、`/dev/nvidia-uvm` 等控制节点。必须再用 `nvidia-smi`（看 Processes 列）
> 与 `fuser -v /dev/nvidia*` 复核，三者都为空才可继续 unbind。否则解绑会阻塞在内核 `nv_pci_remove`
> 等引用计数归零，把卡拖入半移除态（见 FAQ-1）。

### 从 B 或 C 回滚到 A

1. `kubectl cordon <NODE_NAME>`，关闭使用直通资源的虚拟机。
2. 把卡绑回 nvidia：

    ```bash
    BDF=<BDF>
    echo "" > /sys/bus/pci/devices/$BDF/driver_override
    echo $BDF > /sys/bus/pci/drivers/vfio-pci/unbind
    echo $BDF > /sys/bus/pci/drivers_probe
    nvidia-smi -L        # 确认这张卡回来了
    ```

3. 下线直通插件：`kubectl delete -f manifests/vfio-dp-daemonset.yaml`，或摘掉节点的 `winvm-vfio` 标签。
4. 恢复标签：`kubectl label node <NODE_NAME> ack.node.gpu.schedule=default --overwrite`，等 ACK 插件就绪。
5. 关掉开机预绑，否则下次重启又会被绑走：

    ```bash
    systemctl disable --now vfio-prebind.service
    rm /etc/winvm/vfio-bdfs.conf
    grubby --update-kernel=ALL --remove-args="modprobe.blacklist=nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm"
    ```

6. 确认 `nvidia.com/gpu` 数量恢复，`kubectl uncordon <NODE_NAME>`。

### 四个容易踩的坑

1. **同一节点、同一资源名不能有两个设备插件。** 共存靠资源名不同，不要改 ACK 插件的资源名。
2. **ACK 插件用 NVML 枚举，看不见 vfio 卡。** 直通出去的卡不计入 `nvidia.com/gpu`；
   节点巡检可能报卡数不符或 `NvidiaDeviceLost`，属预期现象。
3. **改节点标签会波及其它按该标签选节点的组件。** 改之前先列出受影响的 DaemonSet：

    ```bash
    kubectl get ds -A -o json | python3 -c "
    import json,sys
    for d in json.load(sys.stdin)['items']:
        s=json.dumps(d['spec']['template']['spec'])
        if 'ack.node.gpu.schedule' in s or 'aliyun.accelerator' in s:
            print(d['metadata']['namespace'], d['metadata']['name'])"
    ```

4. **换绑前必须确认没有进程持卡。** 否则解绑会阻塞在内核里，见 FAQ-1。

## 节点环境预检与后检


**目的**：上线前确认节点条件，测试后确认卡没被搞坏。

**是否需要做**：预检必做（步骤一）；后检建议做，尤其是做过强制回收或换绑之后。

`winvm-preflight.sh` 默认模式（预检）只读，不修改配置、不加载模块、不解绑驱动。
**例外**：`--post-test` 后检在发现异常卡时会调用 `gpu-recover.sh` 尝试恢复，涉及解绑驱动、写 PCI 寄存器、
重新枚举等写操作，属**破坏性**模式：需交互输入 `yes` 或显式 `--yes` 授权后才执行。
只想只读巡检（只判不修）时用 `--post-test --no-recover`，或干脆不加 `--post-test`。检查项：

| 检查类别 | 具体内容 |
| --- | --- |
| CPU 与 KVM | `vmx`/`svm` 标志、`/dev/kvm` 存在与可读写、kvm 模块、nested 状态 |
| IOMMU | `iommu_groups` 数量、cmdline 是否显式开启、`iommu=pt`、内核日志的 DMAR/AMD-Vi 记录 |
| VFIO | `vfio`/`vfio_pci`/`vfio_iommu_type1` 模块、`/dev/vfio/vfio`、已有组节点 |
| GPU 与隔离 | 每张卡的 PCI 地址、当前驱动、IOMMU 组、组成员、是否支持 `driver_override`、驱动版本 |
| 换绑可行性 | 是否有进程常驻持有 GPU 设备节点、cmdline 是否 blacklist 了 nvidia |
| 内存 | 可用内存、`memlock` 限制、1 GiB 大页数量 |
| 用户态组件 | 宿主是否有 QEMU 与 OVMF（容器自带则可忽略） |
| Kubernetes | 节点资源上报、标签与污点、CSI 驱动、StorageClass、VolumeSnapshotClass、可用区 |

用法与退出码：

```bash
sudo bash winvm-preflight.sh --skip-k8s                        # 节点上
bash winvm-preflight.sh --k8s-only --node <NODE_NAME>          # 运维机上
sudo bash winvm-preflight.sh --node <NODE_NAME>                # 节点上同时有 kubeconfig
sudo bash winvm-preflight.sh --resource <资源名>                # 自定义资源名
sudo bash winvm-preflight.sh --post-test --no-recover          # 后检只判不修（只读）
sudo bash winvm-preflight.sh --post-test                       # 后检+自动恢复（破坏性，需交互 yes）
sudo bash winvm-preflight.sh --post-test --yes                 # 后检+自动恢复，非交互授权（流水线慎用）
```

退出码 `0` 表示无 FAIL，`1` 表示有 FAIL，`2` 表示参数错误，可直接作为流水线门禁。

在节点调试容器里执行：

```bash
kubectl -n <NAMESPACE> exec <DEBUG_POD> -- chroot /host bash /usr/local/bin/winvm-preflight.sh --skip-k8s
```

后检模式逐张检查驱动、IOMMU 组、设备节点、BAR 分配与 Resizable BAR 档位。发现异常卡时：
`--no-recover` 只报告并建议先 `gpu-recover.sh --dry-run` 看动作；否则打印将执行的动作清单与目标卡，
经授权（交互 `yes` 或 `--yes`）后才调用 `gpu-recover.sh --apply --yes` 恢复并复验：

| 输出 | 含义 | 退出码 |
| --- | --- | --- |
| `RESULT=PASS` | 所有直通卡健康 | 0 |
| `RESULT=RECOVERED` | 发现异常并已自动恢复 | 0 |
| `RESULT=FAILED` | 恢复后仍异常，需人工介入或重启 | 1 |

后检的参考输出：

```
== 后检：直通 GPU 健康状态 ==
        0000:96:00.0 OK driver=vfio-pci group=68 BAR已分配
        0000:d7:00.0 OK driver=vfio-pci group=39 BAR已分配
        0000:ed:00.0 OK driver=vfio-pci group=14 BAR已分配
        0001:04:00.0 OK driver=vfio-pci group=295 BAR已分配
[PASS] 后检通过：所有直通卡健康
RESULT=PASS
```
