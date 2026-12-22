# Windows GPU 虚拟机（GPU 直通）

在 ACK 的 GPU 裸金属节点上，把整张 NVIDIA GPU 直通给运行在容器中的 Windows 虚拟机；
虚拟机的系统盘由云盘快照克隆而来，随 Pod 创建自动生成、随 Pod 删除自动销毁。

完整文档见 GitHub Pages 的「Windows GPU 虚拟机」章节，或 `docs/windows-gpu-vm/`。

## 能做什么

- 一台 Windows 虚拟机直通 1 张或多张 GPU；同一节点可同时运行多台各占一张卡的虚拟机。
- GPU 由 Kubernetes 调度器分配，业务 Pod 使用 `privileged: false`。
- 系统盘使用通用临时卷（Generic Ephemeral Volume）+ `dataSource` 指向 VolumeSnapshot，实现自动克隆与回收。
- 可通过 E2B 接口认领沙箱、通过 envd 接口执行命令与读写文件。
- 提供节点预检、开机预绑、GPU 故障分级恢复与多轮稳定性测试脚本。

## 目录结构

```
windows-gpu-vm/
├── vfio-dp/          # Go 设备插件：上报可直通 GPU，Allocate 返回设备节点
├── scripts/          # 节点预检、开机预绑、虚拟机启动、恢复、自动化与测试
├── manifests/        # DaemonSet、快照与克隆、单卡/多卡/多 VM 与池化示例
└── image/            # 虚拟机容器镜像 Dockerfile 与 guest 命令服务
```

## 构建设备插件

```bash
cd vfio-dp
make build                                  # 本地二进制 bin/vfio-dp
make image IMG=<REGISTRY>/vfio-dp TAG=v2.1.0 # 容器镜像
make push  IMG=<REGISTRY>/vfio-dp TAG=v2.1.0
```

镜像需推送到您的集群可拉取的仓库。`manifests/vfio-dp-daemonset.yaml` 中的镜像地址、命名空间与
`imagePullSecrets` 请替换为您自己的值。

## 最小可用路径

1. **预检节点**：`sudo bash scripts/winvm-preflight.sh --skip-k8s`，要求 `FAIL=0`。
2. **开机预绑 GPU**（需重启一次）：写 `/etc/winvm/vfio-bdfs.conf`，安装
   `scripts/vfio-prebind.sh` 与 `scripts/vfio-prebind.service`，加内核参数
   `modprobe.blacklist=nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm`，然后 cordon 并重启节点。
3. **部署设备插件**：给节点打标签 `winvm-vfio=enabled`，`kubectl apply -f manifests/vfio-dp-daemonset.yaml`。
4. **给母盘打快照**：`kubectl apply -f manifests/snapshot-and-clone.yaml` 中的快照部分。
5. **投放启动脚本**：
   `kubectl -n <NAMESPACE> create configmap winvm-launch --from-file=scripts/launch-winvm.sh --from-file=scripts/winvm-qmp.py`
6. **起虚拟机**：`kubectl apply -f manifests/pod-single-gpu.yaml`，约 1 分钟后在虚拟机内执行 `nvidia-smi` 应看到 GPU。

删除 Pod 时，克隆出的云盘会一并删除。

## 脚本一览

| 脚本 | 用途 |
| --- | --- |
| `scripts/winvm-preflight.sh` | 节点环境预检（默认只读）。`--post-test` 属**破坏性**后检：逐卡校验并可触发恢复，需 `--yes`；加 `--no-recover` 则只校验不恢复 |
| `scripts/vfio-prebind.sh` / `.service` | 开机把指定 GPU 绑到 vfio-pci，并设置 `disable_idle_d3=1` |
| `scripts/launch-winvm.sh` | 通用启动脚本：0/1/N 卡、单/多 VM、端口与 MAC 与磁盘参数化、启动计时、优雅关机 |
| `scripts/gpu-recover.sh` | GPU 掉链诊断（默认只读，`--dry-run` 只打印）。分级恢复需显式 `--apply` 并二次确认；Resizable BAR 期望档位从本卡能力推导，读不到只告警不判坏 |
| `scripts/winvm-qmp.py` | 通过 QMP 截屏、发送键盘与鼠标事件 |
| `scripts/winvm-mkpod.sh` | 按参数生成 Pod YAML |
| `scripts/winvm-e2b.py` | E2B 认领与 envd 数据面客户端（无第三方依赖） |
| `scripts/winvm-bench.py` | 由 envd 驱动的 3D 基准全流程，取回成绩与采样 |
| `scripts/winvm-soak.sh` | 多轮起停稳定性测试，统计 PCIe 掉链次数 |
| `scripts/winvm-clone-timing.py` | 克隆与回收的分段计时 |

所有脚本均支持 `--help` 或在头部注释中给出完整参数表；环境相关项（节点、命名空间、镜像、卡地址、工作目录等）均可用参数或环境变量覆盖。
`--help` 与 `--dry-run` 不做任何写操作。优雅关机宽限期由 `launch-winvm.sh` 的常量单一来源决定，
`winvm-mkpod.sh` 通过 `bash scripts/launch-winvm.sh --print-grace` 取值，避免两处各写一个数。

## 关键约束

- 直通要求节点为裸金属、IOMMU 已开启、目标 GPU 独占 IOMMU group。
- 开机预绑必须早于 NVIDIA 驱动加载；有进程持卡时运行时解绑会阻塞。
- 多卡时 64 位 MMIO 窗口（`pci-hole64-size`）必须随卡数放大。
- 阿里云云盘 CSI 不支持 PVC 到 PVC 克隆，克隆必须走 VolumeSnapshot。
- StorageClass 的 `reclaimPolicy` 必须为 `Delete`，否则云盘不会随 PVC 删除。
- 强制终止 QEMU 可能导致个别 GPU 掉链，请使用脚本内置的优雅关机流程。
- **IOMMU group 编号跨重启会变**，脚本与 YAML 都在运行时解析，请勿写死。
- 设备插件出厂为 `privileged: false` + `allowPrivilegeEscalation: false` + `readOnlyRootFilesystem: true`
  + `capabilities: {drop: ["ALL"], add: ["SYS_ADMIN"]}`，**仍不是特权容器**，健康门禁完整。
  `SYS_ADMIN` 仅用于读取完整 PCI 配置空间做 MSI-X PBA 校验。
  若您的安全策略不允许该能力，可改成 `capabilities: {drop: ["ALL"]}`：插件会自动跳过 MSI-X 校验并打印一次告警，
  BAR 地址校验仍生效，但**「BAR 起始非 0、ReBAR 掉档导致 PBA 越界」这类坏卡会被判成健康**，
  您可能遇到「插件说健康、虚拟机起不来」。两种配置的对照见文档「GPU 可靠性」章节。
- 极少数情况下 GPU 掉链后会**重枚举为交换机占位端点**（`lspci` 不再是 NVIDIA 厂商 ID），
  此时解绑/重绑、`remove`+`rescan`、槽位电源循环均无效，**只能重启节点**恢复。
  识别方法与分级恢复顺序见文档的可靠性与常见问题章节。

## 许可

遵循本仓库根目录的 LICENSE。
