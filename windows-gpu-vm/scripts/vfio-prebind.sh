#!/usr/bin/env bash
# vfio-prebind.sh — 开机时把指定 GPU 预绑到 vfio-pci（早于 nvidia 驱动加载）
#
# 为什么要在开机时绑：nvidia 驱动一加载就会 claim 所有 NVIDIA 卡，之后监控/巡检类进程会常驻持有
# /dev/nvidia* 设备节点（/dev/nvidia0、/dev/nvidia1 …）；此时运行时 unbind 会卡在 nv_pci_remove 等 usage_count 归零，形成死锁。
# 开机先把目标卡交给 vfio-pci，nvidia 加载时会自动跳过它们，监控也就永远拿不到这些卡。
#
# 只用 per-device driver_override，**绝不使用 vfio-pci.ids**（那会按厂商/设备 ID 绑走所有同型号卡）。
#
# 写操作分区：本脚本**不是只读脚本**。会加载 vfio/nvidia 模块、写 disable_idle_d3、
# 写 driver_override 与 drivers_probe。`--help` 只打印本注释块，不做任何写操作。
# 每次 sysfs 写入都检查返回值：单卡失败记 FAIL 并继续处理其余卡；退出码 0=全部成功，1=有失败项。
#
# 配置：/etc/winvm/vfio-bdfs.conf，一行一个 BDF，# 开头为注释。BDF 用 `lspci -Dnn` 在本机查，
# 形如 `<domain>:<bus>:<device>.<function>`；domain 不一定是 0000，**不要照抄别处的地址**。例：
#   <BDF_1>
#   <BDF_2>
#
# 持久化 disable_idle_d3（推荐，避免只依赖运行时写入）：
#   echo 'options vfio-pci disable_idle_d3=1' > /etc/modprobe.d/vfio.conf
#
# 配套内核 cmdline（阻止 udev 自动加载 nvidia，由本脚本收尾加载）：
#   grubby --update-kernel=ALL --args="modprobe.blacklist=nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm"
set -euo pipefail

case "${1:-}" in
  -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
  '') ;;
  *) echo "unknown arg: $1（本脚本只接受 --help；配置项见 --help）" >&2; exit 2 ;;
esac

CONF="${VFIO_BDF_CONF:-/etc/winvm/vfio-bdfs.conf}"
LOG=/var/log/vfio-prebind.log
FAIL=0
exec > >(tee -a "$LOG") 2>&1

echo "=== vfio-prebind $(date -u +%FT%TZ) ==="
# 关键：禁止 vfio-pci 在设备空闲时把它置入 D3。
# 实测该参数可运行时写入；这里在绑定前先设好，避免 VM 回收后出现
# "Unable to change power state from D0 to D3hot, device inaccessible" → PCIe 掉链。
modprobe vfio-pci || echo "WARN modprobe vfio-pci failed（可能已编进内核）"
if [ -w /sys/module/vfio_pci/parameters/disable_idle_d3 ]; then
  if echo 1 > /sys/module/vfio_pci/parameters/disable_idle_d3; then
    echo "disable_idle_d3=$(cat /sys/module/vfio_pci/parameters/disable_idle_d3)"
  else
    echo "FAIL 写 disable_idle_d3 失败：VM 回收后可能掉链；用 /etc/modprobe.d/vfio.conf 固化后重启"
    FAIL=1
  fi
else
  echo "WARN disable_idle_d3 不可写（vfio-pci 未加载或参数只读）"
  echo "     remediation: echo 'options vfio-pci disable_idle_d3=1' > /etc/modprobe.d/vfio.conf"
fi
if [ ! -f "$CONF" ]; then
  echo "no config $CONF, nothing to prebind"
else
  modprobe vfio_iommu_type1 || echo "WARN modprobe vfio_iommu_type1 failed（新内核可能已并入 vfio 核心）"
  while read -r bdf _; do
    case "$bdf" in ''|'#'*) continue ;; esac
    d="/sys/bus/pci/devices/$bdf"
    if [ ! -d "$d" ]; then echo "SKIP $bdf: not present"; continue; fi
    cur="$(basename "$(readlink "$d/driver" 2>/dev/null)" 2>/dev/null || echo none)"
    if [ "$cur" = "vfio-pci" ]; then echo "OK   $bdf already vfio-pci"; continue; fi
    if [ "$cur" != "none" ] && [ -n "$cur" ]; then
      echo "SKIP $bdf: already bound to $cur (prebind must run before that driver loads)"
      continue
    fi
    if ! echo vfio-pci > "$d/driver_override"; then
      echo "FAIL $bdf: 写 driver_override 失败"; FAIL=1; continue
    fi
    if ! echo "$bdf" > /sys/bus/pci/drivers_probe; then
      echo "FAIL $bdf: 写 drivers_probe 失败"; FAIL=1; continue
    fi
    sleep 0.3
    now="$(basename "$(readlink "$d/driver" 2>/dev/null)" 2>/dev/null || echo none)"
    grp="$(basename "$(readlink "$d/iommu_group" 2>/dev/null)" 2>/dev/null || echo '-')"
    if [ "$now" != "vfio-pci" ]; then
      echo "FAIL $bdf driver=$now iommu_group=${grp}（期望 vfio-pci）"; FAIL=1; continue
    fi
    echo "BIND $bdf driver=$now iommu_group=$grp"
  done < "$CONF"
fi

# 预绑完成后再加载 nvidia，其余卡照常给普通 GPU 容器使用（cmdline blacklist 挡住了自动加载）
for m in nvidia nvidia_uvm nvidia_modeset nvidia_drm; do
  modprobe "$m" || echo "WARN modprobe $m failed"
done
sleep 2
echo "--- nvidia-smi -L ---"
nvidia-smi -L 2>/dev/null || echo "(nvidia-smi unavailable)"
echo "--- vfio groups ---"
ls -l /dev/vfio/ 2>/dev/null || echo "(no /dev/vfio directory)"
echo "=== prebind done $(date -u +%FT%TZ) FAIL=$FAIL ==="
exit "$FAIL"
