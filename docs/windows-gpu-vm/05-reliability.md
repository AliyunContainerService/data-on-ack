---
sidebar_position: 5
title: GPU 可靠性
---

## GPU 可靠性：风险、规避与恢复


**目的**：避免测试或回收操作把 GPU 弄成不可用，并在出问题时能自己救回来。

**是否需要做**：规避项已内置在本文脚本中，按快速开始做即默认生效。故障判断与恢复建议上线前阅读。

### 风险与根因

虚拟机被强制终止时，个别 PCIe 槽位可能掉链，宿主把设备热移除后重新枚举。内核日志会出现：

```
pcieport 0000:ec:00.0: pciehp: Slot(611): Link Down
pcieport 0000:ec:00.0: pciehp: Slot(611): Card not present
vfio-pci 0000:ed:00.0: vfio_bar_restore: reset recovery - restoring BARs
vfio-pci 0000:ed:00.0: Unable to change power state from D0 to D3hot, device inaccessible
```

之后可能出现三种表现：卡的驱动绑定丢失、IOMMU 组号变化甚至与上游桥合并；
`lspci` 把它显示成平台占位端点（例如 `Broadcom / LSI Virtual PCIe Placeholder Endpoint [1000:02b2]`）；
起虚拟机时 QEMU 报 `hardware reports invalid configuration, MSIX PBA outside of specified BAR`。

根因是重新枚举时**大 BAR 没有被重新分配**，且 **Resizable BAR 档位掉回最小值**。
参考机型正常时 BAR1 为 128 GiB，异常时 `lspci` 显示 `current size: 1MB`，`resource` 文件里对应地址为 0。
MSI-X 的 PBA 指向 BAR0 的 `0xba0000` 偏移，而 BAR0 未分配，于是 QEMU 判定越界。

触发路径上还有一个因素：`vfio-pci` 模块参数 `disable_idle_d3` 默认为 `N`，允许 vfio 在设备空闲时置入 D3，
与日志中的 `D0 → D3hot, device inaccessible` 直接对应。

> **说明**
> 该链路 `LnkCtl: ASPM Disabled`，**ASPM 不是诱因**。
> `LnkCap` 标了 `Surprise-`（不支持意外移除），但热插拔控制器仍会按移除处理，不能指望平台兜住。

### 规避配置

1. 禁止 vfio 把空闲设备置入 D3。该参数可运行时写入，也要持久化：

    ```bash
    echo 1 > /sys/module/vfio_pci/parameters/disable_idle_d3
    echo "options vfio-pci disable_idle_d3=1" > /etc/modprobe.d/vfio-winvm.conf
    ```

    `vfio-prebind.sh` 已在绑定前完成这件事，日志里会打印 `disable_idle_d3=Y`。

2. 优雅关闭虚拟机。`launch-winvm.sh` 收到 `SIGTERM` 时先发 QMP `system_powerdown` 让 Windows 自己关机，
   最多等 `SHUTDOWN_WAIT`（默认 90 秒），仍未退出才 `SIGTERM`，再等 `SHUTDOWN_MARGIN`（默认 30 秒），最后才 `SIGKILL`。
   宽限期由这两个常量推导：`terminationGracePeriodSeconds = SHUTDOWN_WAIT + SHUTDOWN_MARGIN`（默认 90+30=120）。
   用 `bash scripts/launch-winvm.sh --print-grace` 只读打印这三个常量；`winvm-mkpod.sh` 生成 YAML 时向启动脚本取该常量，
   手填的 `--grace` 若 ≤ `SHUTDOWN_WAIT` 会被拒绝（宽限期必须大于优雅关机等待，否则关机还没完成就被强杀）。

3. 不要对正在使用的卡做 `remove` / `rescan`。这类操作只用于「卡已空闲且异常」时的恢复。

4. 多卡时放大 MMIO 窗口，并确认上游桥窗口足够。内核日志出现
   `bridge window ... can't assign; no space` 说明宿主侧窗口不足，兜底手段是内核参数 `pci=realloc`（需重启）。

5. `reset_method` 可择优。`/sys/bus/pci/devices/<BDF>/reset_method` 默认 `flr bus`。
   若某机型上某种复位方式更容易掉链，可只保留更稳的那种，改完做后检。

### 分级恢复

**图 8：GPU 故障分级恢复。** 这张图是一棵决策树，按判定条件逐级处理，告诉您每一步该做什么、什么时候该停手。

```mermaid
flowchart TB
  SYM["现象：虚拟机被强杀后<br/>日志出现链路掉线、设备不可访问<br/>或 QEMU 报 MSI-X PBA 越界"] --> L0{"该卡是否有进程持有？"}
  L0 -->|"有"| STOP["停止操作<br/>先释放持有者，或改用开机预绑<br/>强行解绑会死锁"]
  L0 -->|"没有"| L1{"设备身份是否正常？<br/>（是否被识别成占位设备）"}
  L1 -->|"异常"| FIX1["L1：移除上游桥后重新扫描总线<br/>让真卡身份回来"]
  L1 -->|"正常"| L2{"大 BAR 是否已分配？<br/>Resizable BAR 是否满档？"}
  FIX1 --> L2
  L2 -->|"未分配 / 档位偏小"| FIX2["L2：写回 Resizable BAR 满档<br/>再 remove + rescan 让内核重新分配"]
  L2 -->|"正常"| L3{"驱动是否为 vfio-pci<br/>且 IOMMU 组可用？"}
  FIX2 --> L3
  L3 -->|"否"| FIX3["L3：重绑 vfio-pci<br/>组内并入上游桥时把桥解绑"]
  L3 -->|"是"| PASS["健康：可交给虚拟机"]
  FIX3 --> CHECK{"复验是否通过？"}
  CHECK -->|"通过"| PASS
  CHECK -->|"不通过"| L4["L4：标记该卡不可用并告警<br/>插件不再把它分配出去<br/>择机维护窗口重启节点"]

  classDef risk fill:#FCE8E6,stroke:#C5221F,color:#111111
  classDef ok fill:#E6F4EA,stroke:#137333,color:#111111
  classDef act fill:#E8F0FE,stroke:#1A73E8,color:#111111
  class SYM,STOP,L4 risk
  class PASS ok
  class FIX1,FIX2,FIX3 act
```

`gpu-recover.sh` 按下表顺序处理，每级之后复验，成功即止。脚本**默认只读诊断**，不做任何写操作；
破坏性恢复要显式 `--apply` 并二次确认（交互输入 `yes` 或加 `--yes`），`--dry-run` 只打印将执行的动作。
ReBAR 期望档位从本卡 `supported:` 列表推导，读不到只 WARN，绝不据此把健康卡判坏。

| 级别 | 判定条件 | 动作 |
| --- | --- | --- |
| L0 | 该卡是否有进程持有 | 有则拒绝换绑并说明，避免死锁 |
| L1 | 设备身份异常（被识别成占位设备） | 移除上游桥后重新扫描总线 |
| L2 | 大 BAR 未分配或 Resizable BAR 档位偏小 | 写回满档后 `remove` + `rescan`，让内核重新分配 |
| L3 | 驱动不是 vfio-pci，或 IOMMU 组不可用 | 重绑 vfio-pci；组内并入上游桥时把桥从 `pcieport` 解绑 |
| L4 | 以上都不通过 | 标记该卡不可用并告警，择机维护窗口重启 |

执行方式：

```bash
sudo bash scripts/gpu-recover.sh                 # 默认只读诊断，不写
sudo bash scripts/gpu-recover.sh --dry-run       # 打印破坏性恢复将执行的动作
sudo bash scripts/gpu-recover.sh --apply         # 真正恢复，需交互输入 yes 确认
sudo bash scripts/gpu-recover.sh --apply --yes   # 非交互授权（流水线慎用）
```

L2 是修复 BAR 的关键。脚本按「本卡 `supported:` 列表的最大档位」判断档位是否偏小，
不是写死 128GB/64GB，因此不会把其他型号的健康卡误判为坏卡。手工命令（以 128 GiB BAR 的卡为例）：

```bash
BDF=<BDF>
# 1. 确认无进程持有，然后从当前驱动解绑（当前绑 vfio-pci 就写 vfio-pci）
echo $BDF > /sys/bus/pci/drivers/nvidia/unbind
# 2. 找到 Resizable BAR 能力偏移（示例 0x134），控制寄存器在 +8
lspci -s $BDF -vvv | grep -A2 "Physical Resizable BAR"
# 3. size 字段在 bits 12:8；128GB = 1MB << 17 = 0x11，低 8 位只读需保留
setpci -s $BDF 0x13c.l=0x1122
# 4. 让内核重新读尺寸并分配
echo 1 > /sys/bus/pci/devices/$BDF/remove
sleep 3
echo 1 > /sys/bus/pci/rescan
# 5. 绑回 vfio-pci
echo vfio-pci > /sys/bus/pci/devices/$BDF/driver_override
echo $BDF > /sys/bus/pci/drivers_probe
lspci -s $BDF -vv | grep Region
```

> **警告**
> 直接写 PCI 配置寄存器属于高级操作。请先确认该卡空闲、无进程持有，并优先使用脚本。
> 不同卡的最大档位不同，用 `lspci -vvv` 的 `supported:` 列表确认后再算 size 值。
> 恢复后 BAR 仍为 0 时，重启节点是最可靠的兜底。

同一张卡恢复前后的实测对比：

| 项 | 恢复前 | 恢复后 |
| --- | --- | --- |
| Region 0（64 MiB） | `e9100000`，已分配 | `26000000000`，size 64M |
| Region 2（BAR1） | 地址 0，未分配 | `24000000000`，size **128G** |
| Region 4（32 MiB） | 地址 0，未分配 | `26004000000`，size 32M |
| Resizable BAR 档位 | 1MB | 128GB |
| 驱动 | 无 / nvidia | vfio-pci |
| QEMU 启动 | 报 MSIX PBA 越界 | 正常启动 |

### 掉链后重枚举为占位端点：软件恢复无效，必须重启

掉链还有一种更严重的失效形态：GPU 重枚举后**不再是 GPU**，而是被平台固件替换成交换机占位端点。
实测有三个识别信号：

1. `lspci -Dnnk -s <BDF>` 的 vendor/device 变成 `1000:02b2`（`Broadcom / LSI Virtual PCIe Placeholder Endpoint`，
   class `0880` System peripheral），不再是 `10de:`（NVIDIA）。
2. `cat /sys/bus/pci/devices/<BDF>/resource` 七行**全 0**（BAR 全未分配）。
3. 设备插件把该卡移出可分配集合：`vfio-dp/gpu` 数量下降（实测 4→3），DP 日志出现
   `device set changed, pushing update`，after 列表里少了这张卡。

这种形态下**软件层恢复手段实测全部无效**：`remove`+`rescan`、给槽位 `power` 写 0（读回仍为 1，槽位由平台/固件管理）、
移除上游桥再整总线 `rescan`，端点都仍是 `1000:02b2`。unbind/rebind 也不适用——端点已不是 GPU。

**唯一有效手段是重启节点**（warm reboot，或 ECS 侧 stop→start 让平台重新挂载 GPU）。
实测重启后 8 卡齐全、该卡恢复 `10de:2bb3` 并自动绑回 vfio-pci、BAR2 恢复 128G、`vfio-dp/gpu` 回到 4。
重启前请先优雅收走业务：`kubectl cordon <NODE_NAME>` +
`kubectl drain <NODE_NAME> --ignore-daemonsets --delete-emptydir-data`，让虚拟机按宽限期优雅关机（见「规避配置」），
避免强杀 QEMU 又造成新的掉链。

> **说明**
> 分级恢复的 L1–L3 适用于「卡仍是 GPU、只是 BAR/驱动异常」的情形；一旦识别为占位端点（上面三个信号），
> 不要在软件层反复尝试，直接安排维护窗口重启。其余健康卡不受影响，业务可先用剩下的卡。

### IOMMU 组号跨重启会变：不要写死

实测同一张卡重启前后 IOMMU 组号会变化（参考环境一张卡由 grp10 变 grp14）。
因此**任何脚本、YAML、文档都不得写死组号**：

- 组号一律运行时从 `/sys/bus/pci/devices/<BDF>/iommu_group` 解析（`basename $(readlink ...)`）。
- 设备插件在 Allocate 时注入 `VFIO_GROUPS`，启动脚本缺省也会从 sysfs 推导，您不需要手填。
- 本文示例输出里的 `grp68/grp39/grp14/...` 只是参考时刻的样例值，会随设备枚举与重启变化，不要照抄进命令。

### 重启后自恢复（实测）

节点重启后无需人工干预即可恢复直通能力，前提是开机预绑单元已 enabled：
实测 `vfio-prebind.service` 为 `enabled`、`ExecMainStatus=0`（`ActiveState=active`、`SubState=exited`），
预绑完成后设备插件注册成功，首帧 `listandwatch initial` 即 4 卡全 Healthy，`vfio-dp/gpu` 恢复 4。
若重启后卡数不对，先查 `cat /var/log/vfio-prebind.log` 与 `systemctl status vfio-prebind.service`。

### 健康门禁：坏卡不进调度

设备插件在把一张卡标成 `Healthy` 之前，除 IOMMU 组检查外还做 BAR 健康校验，分两层：

- **BAR 地址门禁（出厂即生效）**：读 `resource`，判据为「**flags≠0 且 start==0 即坏**」（不看 end，也不限于内存 BAR）。
  掉链重枚举后大 BAR 未分配的卡会在这一步被拦下，**无需任何额外能力**。
  实测：出厂 `drop:[ALL]`（`CapEff=0`）下 `resource` 完全可读，该分支两种权限都能触发。
- **MSI-X PBA 校验（需要 `SYS_ADMIN`，出厂默认已授予）**：读完整 PCI 配置空间，校验 MSI-X 的 PBA 所引用的 BAR
  必须存在、已分配，且 `offset + 8` 不超过该 BAR 大小。读取完整配置空间需要 `CAP_SYS_ADMIN`：
  实测同一张真卡，`drop:[ALL]`（`CapEff=0`）下 `wc -c < config` = **64**（capptr=0x40，capability 循环条件 `66<=64` 为假），
  插件**跳过** MSI-X 校验并打一条一次性 `Warn`；加 `SYS_ADMIN`（`CapEff=0000000000200000`）后 config = **4096**，
  MSI-X 校验完整生效。

**出厂配置默认授予 `SYS_ADMIN`，门禁完整。** 随附 DaemonSet 为 `privileged: false` +
`capabilities: {drop: ["ALL"], add: ["SYS_ADMIN"]}`（仍**不是特权容器**），该能力仅用于读取完整 PCI 配置空间做 MSI-X 校验。
之所以默认授予：夹具实测「BAR 起始地址非 0、但 ReBAR 掉档导致 MSI-X PBA 越界」的坏卡
（与掉链重枚举后 ReBAR 掉档**同类**的故障形态，构造 sysfs 夹具验证、真机未复现），
在只有 `drop:[ALL]` 时会被插件**报成 Healthy**——BAR 地址门禁只覆盖 `start==0` 那一类，漏掉 ReBAR 掉档这类。

若您出于安全策略去掉 `SYS_ADMIN`，代码自适应降级：配置空间被截断时跳过 MSI-X 校验并打一次 Warn，BAR 地址校验仍生效，
但**ReBAR 掉档这类坏卡会被判成健康**，可能出现「插件说健康、VM 起不来」。两种配置的取舍：

```yaml
# 配置 A（出厂默认，推荐）：门禁完整，BAR 地址 + MSI-X PBA 都校验
securityContext:
  privileged: false
  capabilities: {drop: ["ALL"], add: ["SYS_ADMIN"]}   # 仍非特权；SYS_ADMIN 仅用于读完整 PCI 配置空间
```

```yaml
# 配置 B（去掉 SYS_ADMIN）：只剩 BAR 地址校验，ReBAR 掉档坏卡会漏检
securityContext:
  privileged: false
  capabilities: {drop: ["ALL"]}
```

| 配置 | BAR 地址门禁（start==0） | MSI-X PBA 校验（ReBAR 掉档/越界） | 后果 |
| --- | --- | --- | --- |
| A：drop ALL + add SYS_ADMIN（默认） | 生效 | 生效 | 坏卡标 Unhealthy，不进调度 |
| B：仅 drop ALL | 生效 | 跳过（Warn） | ReBAR 掉档坏卡被判 Healthy，VM 可能起不来 |

不满足就标 `Unhealthy` 并给出具体原因，调度器不会把它分给新的虚拟机。各分支字符串与代码一致：

```
# BAR 地址门禁（resource 侧，两种权限都能触发；夹具验证）
<BDF>/grp<N>/Unhealthy(BAR unhealthy: BAR0 implemented but address is 0 (not assigned after re-enumeration))
# MSI-X 分支一：PBA 引用的 BAR 未分配（size==0；夹具验证，真机未复现）
<BDF>/grp<N>/Unhealthy(BAR unhealthy: MSI-X PBA in BAR0 but that BAR is unassigned)
# MSI-X 分支二：PBA 偏移超出 BAR 大小（size>0；夹具验证，真机未复现）
<BDF>/grp<N>/Unhealthy(BAR unhealthy: MSI-X PBA offset 0xba0000 outside BAR0 (size 0x400000))
```

> **说明**
> 上面三条 BAR/MSI-X 字符串来自**构造 sysfs 夹具**，**真机未复现** BAR 异常场景（真卡当前全部 Healthy），
> 不得当作真卡实测。两条 MSI-X 文案不可混用：`size==0` 走 unassigned 分支，`size>0` 才可能 outside。

真机实测出现过的 Unhealthy 只有两种（可引用）：设备节点缺失 `Unhealthy(missing device node /dev/vfio/<group>)`
与 IOMMU 组不可用 `Unhealthy(iommu group ... not viable, foreign driver on: ...(pcieport))`
（见「结果验证与实测数据」的设备插件鲁棒性表）。

随时查看每张卡的判定：

```bash
kubectl -n <NAMESPACE> exec <DP_POD> -- wget -qO- http://127.0.0.1:8080/devices
```

### 哪些操作有风险

| 操作 | 风险 | 建议 |
| --- | --- | --- |
| 删 Pod 且宽限期很短 | QEMU 被强杀，可能掉链 | 宽限期不小于 120 秒，用本文的优雅关机脚本 |
| 对在用卡做 `remove` / `rescan` | 设备被抽走，虚拟机崩溃 | 只在卡空闲且异常时用于恢复 |
| 有进程持卡时解绑 | 内核里死锁，卡进入半移除态 | 先查持有者；共享节点改用开机预绑 |
| 改 `reset_method` 后不复验 | 换到更容易掉链的复位方式 | 每次改完跑 `--post-test` |
| 恢复后直接把卡交给业务 | BAR 可能仍不正确 | 让设备插件的健康门禁把关 |
