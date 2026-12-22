---
sidebar_position: 6
title: 结果验证与实测数据
---

## 结果验证与实测数据


本节数据来自「需要准备什么」中列出的参考环境。您的结果会随机型、云盘规格与网络变化，这里给出量级参考。
所有数字都标注了口径。

### 资源与直通

| 验证项 | 实测结果 |
| --- | --- |
| 混合模式两种资源共存 | `nvidia.com/gpu=4`（ACK 插件）与 `vfio-dp/gpu=4`（直通插件）同时上报 |
| IOMMU 隔离 | 每张直通卡独占一个组，组成员只有该卡本身 |
| 单虚拟机双卡 | 虚拟机内列出 2 张卡，PCI 地址 `00:08.0` 与 `00:09.0`，UUID 不同 |
| 同节点 3 台虚拟机 | 各占 1 张卡，三台虚拟机内的 GPU UUID 两两不同 |
| 非特权 | `privileged: false`，仅添加 SYS_ADMIN、SYS_RAWIO、NET_ADMIN、IPC_LOCK、SYS_RESOURCE |
| 每张卡 BAR1 | 128 GiB；双卡时 MMIO 窗口设 512 GiB |

### 云盘克隆与回收

| 阶段 | 实测 | 口径 |
| --- | --- | --- |
| 创建 Pod → PVC 出现 | 同秒 | 从 `kubectl apply` 起算 |
| PVC 出现 → Bound | 约 2 秒 | Bound 表示云盘克隆完成 |
| Bound → 容器启动 | 约 3 秒 | 含 attach 与设备挂载 |
| `apply` → 容器启动 | 约 5 秒 | 端到端 |
| 删 Pod → PVC 消失 | 约 0.1 秒 | 从 Pod 对象消失起算，属主级联 |
| Pod 消失 → 云盘删除 | 单个约 7 秒；3 个并发约 16 秒 | 从 Pod 对象消失起算，以 PV 消失为准 |
| 发出 delete → 云盘删除 | 单个约 30 秒；3 个并发约 38–39 秒 | 端到端，含优雅关机等待 |
| 云侧确认 | 按盘 ID 查询返回 `TotalCount=0` | 确认云盘真的删除 |
| PVC→PVC 克隆 | 不支持，报 `controller CLONE_VOLUME capability is not reported` | 阿里云云盘 CSI 限制 |

> **说明**
> 回收计时有三个锚点：`delete_issued`（发出 delete 命令）、`pod_gone`（Pod 对象消失）、`pv_gone`（PV 对象消失，云盘已删）。
> 同一基准下，并发把「Pod 消失后删盘」从约 7 秒拖到约 16 秒（CSI 并发回收），**不是 7→38 的 5 倍**；
> 38 秒是「从发出 delete 起算」的端到端值，含该次回收约 22 秒的优雅关机等待。
> 运行中虚拟机的完整优雅关机耗时另见「多轮起停稳定性」（95–97 秒）。

### 启动耗时

**图 9：冷休眠与恢复。** 这张图说明关机落盘、打快照、从快照起新盘新虚拟机的顺序，以及计时口径。

```mermaid
flowchart TB
  RUN["运行中的 Windows 虚拟机"] -->|"干净关机，数据落盘"| OFF["虚拟机已关机"]
  OFF -->|"对系统盘打快照"| SNAP["母盘快照<br/>readyToUse=true"]
  SNAP -->|"新 Pod 从快照克隆新盘"| NEW["新云盘 + 新虚拟机"]
  NEW --> T0["T0：QEMU 进程启动"]
  T0 --> T1["T1：虚拟机内可执行命令<br/>实测 冷盘 74 秒 / 预热后 22 秒"]
  T1 --> T2["T2：桌面可用（QMP 截屏确认）<br/>判定方式：截屏出现登录屏或桌面"]
  NOTE["口径：T0/T1/T2 都相对 QEMU 启动计时<br/>本文给出 T0→T1 实测值<br/>快照盘懒加载：首启慢，读过一遍后变快"]
  T2 --- NOTE

  classDef vm fill:#F3E8FD,stroke:#8430CE,color:#111111
  classDef disk fill:#FFF4E5,stroke:#E8710A,color:#111111
  classDef note fill:#FEF7E0,stroke:#B06000,color:#111111
  class RUN,OFF,NEW vm
  class SNAP disk
  class T0,T1,T2,NOTE note
```

口径：`T0` = QEMU 进程启动；`T1` = 虚拟机内命令服务返回 `rc=0`（可执行命令）；
`T2` = QMP 截屏出现登录屏或桌面。下表为 `T0 → T1`。

| 场景 | T0 → T1 |
| --- | --- |
| 刚从快照克隆的盘，首次启动（懒加载） | 74 秒 |
| 同一块克隆盘，干净关机后再启动（已预热） | 22 秒 |
| 并发新克隆 3 块盘：单卡虚拟机 | 22 秒、22 秒 |
| 并发新克隆：双卡虚拟机 | 39 秒 |
| 池化沙箱：单卡 | 27 秒 |
| 池化沙箱：双卡 + 冷克隆盘 | 148 秒 |

第一次从快照克隆启动明显慢，数据读过一遍后就快。对首启延迟敏感的业务可以提前预热快照数据，
或保留一块已预热的盘作为常驻实例。

### 多轮起停稳定性

口径：连续 5 轮「创建虚拟机 → 等到可执行命令 → 删除 Pod（优雅关机）→ 后检」，
卡数序列为 1、2、1、2、1；已开启 `disable_idle_d3=1`，宽限期 120 秒。
统计内核日志中 `Link Down` 事件的新增次数。

| 轮次 | 卡数 | T0 → T1 | 删除耗时 | 后检结果 | 新增掉链 |
| --- | --- | --- | --- | --- | --- |
| 1 | 1 | 28 秒 | 97 秒 | PASS | 0 |
| 2 | 2 | 100 秒 | 96 秒 | PASS | 0 |
| 3 | 1 | 29 秒 | 96 秒 | PASS | 0 |
| 4 | 2 | 41 秒 | 96 秒 | PASS | 0 |
| 5 | 1 | 80 秒 | 95 秒 | PASS | 0 |

5 轮共 0 次新增掉链，结束后 4 张直通卡全部健康，两种资源数量仍为 4 / 4。
删除耗时接近 96 秒，是 Windows 正常关机所需时间，属预期。
作为对照：在未开启该参数且直接强杀 QEMU 的情况下，同一张卡曾出现掉链并需要恢复。

> **说明**
> 该统计说明规避配置有效，不等于风险为零。仍建议保留后检步骤与恢复脚本。

### 3D 基准

Unigine Heaven Benchmark 4.0 Basic Edition，Direct3D11，1280x791 窗口，Quality High，Tessellation Disabled。
全过程由 E2B 认领 + envd 下发，成绩页由 envd `/files` 取回。

| 指标 | 单卡虚拟机 | 双卡虚拟机 |
| --- | --- | --- |
| Score | 781 | 734 |
| FPS | 31.0 | 29.1 |
| Min FPS | 23.5 | 23.8 |
| Max FPS | 32.2 | 32.4 |
| GPU 0 利用率 | 10% 到 28%，均值 18.5% | 0% 到 17%，均值 9.2% |
| GPU 1 利用率 | 不适用 | **全程 0%** |
| GPU 0 显存占用 | 619 到 660 MiB | 53 到 567 MiB |
| GPU 0 功耗 | 18.3 到 29.6 W | 4.2 到 51.5 W |
| 采样点数 | 89（每 3 秒一次） | 102 / 卡 |

**双卡的诚实结论**：多卡直通可用，两张卡在虚拟机内都正常；但 Heaven 是单卡负载，
只用 GPU 0 渲染，GPU 1 利用率全程为 0。两次成绩的差异属正常波动，
**不能理解为多卡会提升跑分，更不能期待线性提升**。多卡的价值是同一个 Windows 里并行跑多个各自指定 GPU 的任务。
需要多卡协同渲染时，请选择支持多 GPU 的应用。

成绩页里的 GPU 型号为 `NVIDIA RTX PRO 5000 72GB Blackwell`，同时列出 `Red Hat VirtIO GPU DOD controller`。
这说明**渲染走 NVIDIA 卡，画面呈现经 virtio 显示适配器**（跨适配器 present）。
这条呈现路径会限制帧率上限，因此帧率与 GPU 利用率都不高，但渲染确实发生在直通卡上。
需要更高呈现性能时，可考虑把显示输出直接接到直通卡。

### 设备插件鲁棒性

| 场景 | 期望行为 | 实测 / 设计行为 |
| --- | --- | --- |
| kubelet 重启 | 自动重新注册 | 日志 `kubelet socket event REMOVE/CREATE` → `restarting plugin server` → `registered with kubelet`，资源数量恢复 |
| 插件 Pod 删除重建 | 自动恢复 | 新 Pod 启动即注册成功 |
| 插件进程被强杀 | 清理陈旧 socket 后恢复 | 日志出现 `removing stale socket` |
| 运行中卡消失 | 推送增量更新 | 实测 `device set changed, pushing update`，after 列表少了该卡，`vfio-dp/gpu` 下降（实测 4→3） |
| 设备节点缺失 | 标 Unhealthy 并说明原因 | 实测 `Unhealthy(missing device node /dev/vfio/<group>)`（掉链后 `/dev/vfio/<group>` 消失） |
| 卡回来但组不可用 | 标 Unhealthy 并说明原因 | 实测 `Unhealthy(iommu group ... not viable, foreign driver on: ...(pcieport))` |
| BAR 异常 | 标 Unhealthy 并说明原因 | **夹具验证，真机未复现**：`BAR unhealthy: MSI-X PBA in BAR0 but that BAR is unassigned`（size==0）/ `BAR unhealthy: MSI-X PBA offset 0xba0000 outside BAR0 (size 0x400000)`（size>0），见「GPU 可靠性」 |
| 卡恢复正常 | 转回 Healthy | 5 秒内推送更新，资源数恢复 |
| 多卡 Allocate | 原子分配 | 一次返回 2 张卡的组节点，共 4 个 DeviceSpec |
| 并发多 Pod | 不串卡 | 3 个 Pod 同时创建，分到 3 张不同的卡 |
| 节点重启 | 自恢复 | 实测 `vfio-prebind.service` enabled、`ExecMainStatus=0`，插件注册后首帧 `listandwatch initial` 4 卡全 Healthy，`vfio-dp/gpu` 恢复 4 |
