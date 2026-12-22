#!/usr/bin/env bash
# launch-winvm.sh — 通用 Windows GPU 虚拟机启动脚本（容器内自管 QEMU）
#
# 覆盖场景：0 卡 / 1 卡 / 多卡；同节点单 VM / 多 VM。
# 所有参数都可用环境变量覆盖；GPU 的 BDF 与 IOMMU group 由设备插件注入的 GPU_BDF 推导，不硬编码。
#
# 参数表（环境变量）
#   VM_NAME          VM 名，决定工作目录/QMP socket/日志名。默认 winvm
#   INSTANCE_INDEX   实例序号（同节点多 VM 用它错开端口与 MAC）。默认 0
#   GPU_BDF          逗号分隔的 GPU BDF 列表，由 vfio-dp 的 Allocate 注入。空 = 不直通 GPU
#   VFIO_GROUPS      逗号分隔的 IOMMU group（可选，缺省时从 sysfs 推导）
#   VCPUS            vCPU 数，默认 16
#   MEM_GIB          内存 GiB，默认 32
#   DISKS            逗号分隔的块设备路径，第一块是系统盘。默认 /dev/cloudsys
#   DISK_FMT         磁盘格式，默认 raw（云盘块设备用 raw；qcow2 文件用 qcow2）
#   PORT_STEP        端口步长，默认 10
#   RDP_PORT_BASE    RDP 端口基数，默认 13389      → 实际 = 基数 + INDEX×STEP
#   EXEC_PORT_BASE   guest 命令服务端口基数，默认 15000（映射 guest 5000）
#   VNC_PORT_BASE    VNC 端口基数，默认 15900      （映射 guest 5900）
#   RDP_PORT/EXEC_PORT/VNC_PORT  直接指定端口（给了就忽略基数+序号）
#   MAC              网卡 MAC，默认按序号生成 d4:be:d9:12:34:<0x58+INDEX>
#   WORK_ROOT        工作根目录（挂宿主目录做持久化），默认 /work
#   OVMF_CODE        UEFI 固件，默认 /usr/share/OVMF/OVMF_CODE_4M.fd
#   OVMF_VARS_SRC    UEFI 变量模板，默认 /work/OVMF_VARS.fd
#   PCI_HOLE64_GIB   64 位 MMIO 窗口大小，缺省按卡数自动放大（宁大勿小；参考机型每卡 BAR1 128GiB）
#   BOOT_TIMING      1 = 记录启动分段计时到 $WORK/boot-timing.log
#   EXEC_READY_WAIT  等待 guest 命令服务就绪的秒数，默认 300
#   SHUTDOWN_WAIT    收到 SIGTERM 后等待 guest 优雅关机的秒数，默认 90（本脚本是宽限期的单一来源）
#   SHUTDOWN_MARGIN  优雅关机超时后 SIGTERM→SIGKILL 的升级余量秒数，默认 30
#                    → Pod 的 terminationGracePeriodSeconds 必须 ≥ SHUTDOWN_WAIT+SHUTDOWN_MARGIN（默认 120）
#   EXTRA_QEMU_ARGS  追加的原生 QEMU 参数（高级用法）
#
# 例：
#   单卡：      GPU_BDF="<BDF_1>" VM_NAME=winvm-a INSTANCE_INDEX=0 bash launch-winvm.sh
#   双卡单 VM： GPU_BDF="<BDF_1>,<BDF_2>" VM_NAME=winvm-2gpu bash launch-winvm.sh
#   两个单卡 VM：分别 GPU_BDF="<BDF_1>" INSTANCE_INDEX=0 与 GPU_BDF="<BDF_2>" INSTANCE_INDEX=1
#   无卡：      GPU_BDF= VM_NAME=winvm-nogpu bash launch-winvm.sh
#   查宽限期：  bash launch-winvm.sh --print-grace   # 只读，打印三个宽限期常量后退出，不启动 QEMU
#
# BDF 正常由设备插件的 Allocate 注入；手工执行时用 `lspci -Dnn` 查本机地址替换 <BDF_n>，不要照抄示例。
# 写操作：创建工作目录/QMP socket、复制 OVMF_VARS、启动 QEMU。`--help` 与 `--print-grace` 不做任何写操作。

set -euo pipefail

# ---------- 优雅关机宽限期（单一来源：manifests 与 winvm-mkpod.sh 都以这两个常量为准） ----------
# SIGTERM → QMP system_powerdown → 最多等 SHUTDOWN_WAIT 秒 → SIGTERM → 最多等 SHUTDOWN_MARGIN 秒 → SIGKILL。
# 强杀 QEMU 会让 vfio 走异常 reset 路径并可能 PCIe 掉链，所以宽限期必须覆盖这两段之和。
SHUTDOWN_WAIT="${SHUTDOWN_WAIT:-90}"
SHUTDOWN_MARGIN="${SHUTDOWN_MARGIN:-30}"
case "$SHUTDOWN_WAIT" in ''|*[!0-9]*) echo "FATAL: SHUTDOWN_WAIT 必须是非负整数" >&2; exit 2 ;; esac
case "$SHUTDOWN_MARGIN" in ''|*[!0-9]*) echo "FATAL: SHUTDOWN_MARGIN 必须是非负整数" >&2; exit 2 ;; esac
TERMINATION_GRACE=$(( SHUTDOWN_WAIT + SHUTDOWN_MARGIN ))

case "${1:-}" in
  -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
  --print-grace)
    printf 'SHUTDOWN_WAIT=%s\nSHUTDOWN_MARGIN=%s\nTERMINATION_GRACE=%s\n' \
      "$SHUTDOWN_WAIT" "$SHUTDOWN_MARGIN" "$TERMINATION_GRACE"
    exit 0 ;;
  '') ;;
  *) echo "unknown arg: $1（参数全部走环境变量，见 --help）" >&2; exit 2 ;;
esac

VM_NAME="${VM_NAME:-$(hostname)}"
INSTANCE_INDEX="${INSTANCE_INDEX:-0}"
GPU_BDF="${GPU_BDF:-}"
VFIO_GROUPS="${VFIO_GROUPS:-}"
VCPUS="${VCPUS:-16}"
MEM_GIB="${MEM_GIB:-32}"
DISKS="${DISKS:-/dev/cloudsys}"
DISK_FMT="${DISK_FMT:-raw}"
PORT_STEP="${PORT_STEP:-10}"
RDP_PORT="${RDP_PORT:-$(( ${RDP_PORT_BASE:-13389} + INSTANCE_INDEX * PORT_STEP ))}"
EXEC_PORT="${EXEC_PORT:-$(( ${EXEC_PORT_BASE:-15000} + INSTANCE_INDEX * PORT_STEP ))}"
VNC_PORT="${VNC_PORT:-$(( ${VNC_PORT_BASE:-15900} + INSTANCE_INDEX * PORT_STEP ))}"
WORK_ROOT="${WORK_ROOT:-/work}"
WORK="$WORK_ROOT/$VM_NAME"
OVMF_CODE="${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}"
OVMF_VARS_SRC="${OVMF_VARS_SRC:-$WORK_ROOT/OVMF_VARS.fd}"
BOOT_TIMING="${BOOT_TIMING:-0}"
EXEC_READY_WAIT="${EXEC_READY_WAIT:-300}"
QMP_SOCK="${QMP_SOCK:-/run/$VM_NAME/qmp.sock}"
LOG="${LOG:-/tmp/qemu-$VM_NAME.log}"

if [ -n "$GPU_BDF" ]; then
  MAC_DEFAULT=$(printf 'd4:be:d9:12:34:%02x' $(( 0x58 + INSTANCE_INDEX )))
else
  MAC_DEFAULT=$(printf 'd4:be:d9:12:35:%02x' $(( 0x58 + INSTANCE_INDEX )))
fi
MAC="${MAC:-$MAC_DEFAULT}"

mkdir -p "$WORK" "$(dirname "$QMP_SOCK")"
# VFIO 直通要把整块 guest 内存锁定；容器需 IPC_LOCK/SYS_RESOURCE 能力
ulimit -l unlimited 2>/dev/null || echo "WARN: ulimit -l unlimited failed (memlock=$(ulimit -l))"

echo "=== winvm-launch $(date -u +%FT%TZ) ==="
echo "VM_NAME=$VM_NAME INSTANCE_INDEX=$INSTANCE_INDEX VCPUS=$VCPUS MEM=${MEM_GIB}GiB"
echo "DISKS=$DISKS FMT=$DISK_FMT"
echo "ports: rdp=$RDP_PORT exec=$EXEC_PORT vnc=$VNC_PORT  mac=$MAC"
echo "work=$WORK qmp=$QMP_SOCK log=$LOG"
echo "graceful: SHUTDOWN_WAIT=${SHUTDOWN_WAIT}s + margin=${SHUTDOWN_MARGIN}s → Pod terminationGracePeriodSeconds 需 ≥ ${TERMINATION_GRACE}"
grep -E 'CapEff|Seccomp' /proc/self/status || true
echo "memlock=$(ulimit -l)"

# ---------- GPU：从分配结果推导 BDF/group，逐张校验 ----------
ARGS=()
NGPU=0
if [ -n "$GPU_BDF" ]; then
  IFS=',' read -r -a BDFS <<< "$GPU_BDF"
  IFS=',' read -r -a GRPS <<< "$VFIO_GROUPS"
  NGPU=${#BDFS[@]}
  for i in "${!BDFS[@]}"; do
    bdf="$(echo "${BDFS[$i]}" | tr -d '[:space:]')"
    [ -n "$bdf" ] || continue
    grp="${GRPS[$i]:-}"
    if [ -z "$grp" ] && [ -e "/sys/bus/pci/devices/$bdf/iommu_group" ]; then
      grp="$(basename "$(readlink "/sys/bus/pci/devices/$bdf/iommu_group")")"
    fi
    if [ -z "$grp" ]; then
      echo "FATAL: GPU $bdf 没有 IOMMU group（IOMMU 未开或未预绑 vfio-pci）"; exit 1
    fi
    for n in "/dev/vfio/$grp" /dev/vfio/vfio /dev/kvm; do
      if [ ! -c "$n" ]; then
        echo "FATAL: 缺设备节点 $n —— 设备插件 Allocate 必须返回该 DeviceSpec，否则 device cgroup 不放行"; exit 1
      fi
    done
    drv="$(basename "$(readlink "/sys/bus/pci/devices/$bdf/driver" 2>/dev/null)" 2>/dev/null || echo none)"
    echo "GPU[$i] bdf=$bdf group=$grp driver=$drv"
    if [ "$drv" != "vfio-pci" ]; then
      echo "FATAL: $bdf 当前驱动是 ${drv}，不是 vfio-pci。请先做预绑。"; exit 1
    fi
    # 每张卡占一个 PCI slot，从 0x8 起递增
    slot=$(printf '0x%x' $(( 0x8 + i )))
    ARGS+=(-device "vfio-pci,host=$bdf,addr=$slot")
  done
  # 64 位 MMIO 窗口：每张卡 BAR1 约 128GiB，窗口不够会导致 guest 无法分配 BAR 而起不来。
  # 取 ≥ 256GiB 且 ≥ 卡数×256GiB 的最小 2 的幂。
  HOLE="${PCI_HOLE64_GIB:-}"
  if [ -z "$HOLE" ]; then
    HOLE=256
    while [ "$HOLE" -lt $(( NGPU * 256 )) ]; do HOLE=$(( HOLE * 2 )); done
  fi
  echo "pci-hole64-size=${HOLE}GiB (NGPU=$NGPU)"
  ARGS+=(-global "q35-pcihost.pci-hole64-size=$(( HOLE * 1024 * 1024 * 1024 ))")
else
  echo "GPU_BDF 为空 → 不直通 GPU（仅 virtio 显示，可用于纯 CPU/磁盘场景）"
fi

# ---------- 磁盘 ----------
IFS=',' read -r -a DSKS <<< "$DISKS"
for d in "${DSKS[@]}"; do
  d="$(echo "$d" | tr -d '[:space:]')"
  [ -n "$d" ] || continue
  if [ ! -e "$d" ]; then echo "FATAL: 磁盘 $d 不存在（检查 volumeDevices/PVC）"; exit 1; fi
  ARGS+=(-drive "file=$d,format=$DISK_FMT,if=virtio,cache=none,aio=native")
  echo "disk: $d ($(blockdev --getsize64 "$d" 2>/dev/null || echo '?') bytes)"
done

# ---------- UEFI 变量（每 VM 独立，避免多 VM 互相覆盖启动项） ----------
VARS="$WORK/OVMF_VARS.fd"
if [ ! -f "$VARS" ]; then
  if [ ! -f "$OVMF_VARS_SRC" ]; then echo "FATAL: 找不到 OVMF_VARS 模板 $OVMF_VARS_SRC"; exit 1; fi
  cp -f "$OVMF_VARS_SRC" "$VARS"
  echo "created per-VM OVMF_VARS: $VARS"
fi

T0=$(date +%s)
if [ "$BOOT_TIMING" = "1" ]; then
  echo "T0 qemu_start_epoch=$T0 $(date -u +%FT%TZ)" > "$WORK/boot-timing.log"
fi

set -x
nohup qemu-system-x86_64 \
  -name "$VM_NAME" \
  -machine q35 -accel kvm -cpu host,-hypervisor -smp "$VCPUS" -m "${MEM_GIB}G" \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
  -drive "if=pflash,format=raw,file=$VARS" \
  "${ARGS[@]}" \
  -device virtio-net-pci,netdev=n0,mac="$MAC" \
  -netdev "user,id=n0,hostfwd=tcp::$RDP_PORT-:3389,hostfwd=tcp::$EXEC_PORT-:5000,hostfwd=tcp::$VNC_PORT-:5900" \
  -display none -vga virtio -device qemu-xhci -device usb-tablet \
  -qmp "unix:$QMP_SOCK,server=on,wait=off" \
  ${EXTRA_QEMU_ARGS:-} \
  > "$LOG" 2>&1 &
QPID=$!
set +x
echo "QEMU pid=$QPID vm=$VM_NAME"
sleep 5
if ! kill -0 "$QPID" 2>/dev/null; then
  echo "FATAL: QEMU 启动失败，日志如下："; cat "$LOG"; exit 1
fi
head -20 "$LOG" || true

# ---------- 启动计时：T1 = guest 可执行命令 ----------
if [ "$BOOT_TIMING" = "1" ]; then
  (
    for _ in $(seq 1 "$EXEC_READY_WAIT"); do
      if grep -q "rc=0" <<< "$(curl -s -m 2 "http://127.0.0.1:$EXEC_PORT/?cmd=hostname" 2>/dev/null)"; then
        T1=$(date +%s)
        echo "T1 exec_ready_epoch=$T1 delta_s=$((T1-T0)) $(date -u +%FT%TZ)" >> "$WORK/boot-timing.log"
        break
      fi
      sleep 1
    done
  ) &
fi

# ---------- 优雅关闭：先让 guest 自己关机，再逐级升级 ----------
# 直接 SIGKILL QEMU 会让 vfio 走异常 reset 路径，个别 PCIe 槽位会掉链（详见对客文档「GPU 可靠性」）。
# 因此收到 SIGTERM 时先发 QMP system_powerdown，等 guest 关机；超时才 SIGTERM，最后才 SIGKILL。
graceful() {
  echo "=== SIGTERM: QMP system_powerdown $(date -u +%FT%TZ) ==="
  QMP_SOCK="$QMP_SOCK" python3 - <<'PY' || true
import os, socket
try:
    s = socket.socket(socket.AF_UNIX); s.settimeout(10)
    s.connect(os.environ["QMP_SOCK"]); f = s.makefile("rw"); f.readline()
    s.sendall(b'{"execute":"qmp_capabilities"}\n'); f.readline()
    s.sendall(b'{"execute":"system_powerdown"}\n'); print("powerdown:", f.readline().strip())
except Exception as e:
    print("qmp powerdown failed:", e)
PY
  for i in $(seq 1 "$SHUTDOWN_WAIT"); do
    kill -0 "$QPID" 2>/dev/null || { echo "QEMU exited gracefully after ${i}s"; return 0; }
    sleep 1
  done
  echo "guest 未在 ${SHUTDOWN_WAIT}s 内关机，升级 SIGTERM（再等最多 ${SHUTDOWN_MARGIN}s）"
  kill -TERM "$QPID" 2>/dev/null || true
  for _ in $(seq 1 "$SHUTDOWN_MARGIN"); do
    kill -0 "$QPID" 2>/dev/null || { echo "QEMU 已在 SIGTERM 后退出"; return 0; }
    sleep 1
  done
  echo "仍未退出，最后才用 SIGKILL"
  kill -KILL "$QPID" 2>/dev/null || true
}
trap graceful TERM INT
while kill -0 "$QPID" 2>/dev/null; do
  # wait 被 SIGTERM 打断时返回 128+15；显式吞掉这个状态，避免 set -e 在优雅关机中途把脚本带走
  sleep 2 & wait $! || true
done
echo "QEMU 已退出，容器结束 $(date -u +%FT%TZ)"
