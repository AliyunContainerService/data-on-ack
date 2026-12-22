#!/usr/bin/env bash
# winvm-preflight.sh — Windows GPU 直通虚拟机 · 节点环境预检
#
# 用途：在一台 GPU 裸金属节点上，判断它是否具备「把整张 GPU 直通给 KVM Windows 虚拟机」的条件。
#       每一项输出 PASS / WARN / FAIL，FAIL 与 WARN 都附 remediation（修复建议）。
#
# 用法：
#   sudo bash winvm-preflight.sh                      # 预检（只读，在节点本机执行，推荐）
#   sudo bash winvm-preflight.sh --node <NODE_NAME>   # 附带 Kubernetes 侧检查（需本机可执行 kubectl）
#   sudo bash winvm-preflight.sh --skip-k8s           # 只查宿主，不查 Kubernetes
#   sudo bash winvm-preflight.sh --k8s-only --node <NODE_NAME>  # 只查 Kubernetes（在运维机上跑）
#   sudo bash winvm-preflight.sh --post-test --no-recover       # 后检：只判不修（只读，巡检流水线用）
#   sudo bash winvm-preflight.sh --post-test                    # 后检：异常时先打印动作，交互确认后才恢复
#   sudo bash winvm-preflight.sh --post-test --yes              # 后检：非交互授权恢复（破坏性，慎用）
#   sudo bash winvm-preflight.sh --resource vfio-dp/gpu   # 自定义直通资源名
#
# 在容器里执行（节点调试 Pod）：
#   kubectl -n <NAMESPACE> exec <DEBUG_POD> -- chroot /host bash /path/to/winvm-preflight.sh --skip-k8s
#
# 模式分区（重要，别把巡检当只读）：
#   **只读**：默认预检、--skip-k8s、--k8s-only、--post-test --no-recover。
#     不修改系统配置、不加载模块、不解绑驱动、不写 PCI 寄存器。
#   **破坏性**：--post-test（不加 --no-recover）在发现异常卡时会调用
#     gpu-recover.sh --apply --yes，可能 unbind 驱动、写 ReBAR 控制寄存器、
#     remove + rescan、解绑上游 PCI 桥。必须显式授权：交互终端输入 yes，或加 --yes；
#     未授权时只报告异常并给出修复建议，不做任何写操作。
#   --help 只打印本说明，不做任何写操作。
#
# 退出码：0 = 无 FAIL；1 = 存在 FAIL；2 = 参数错误。
# 本脚本刻意只用 set -u（不用 -e）：巡检要跑完所有检查项再汇总，单项失败不应中断后续检查。

set -u
export LC_ALL=C

NODE_NAME=""
SKIP_K8S=0
K8S_ONLY=0
POST_TEST=0
NO_RECOVER=0
ASSUME_YES=0
RECOVER_SCRIPT="${RECOVER_SCRIPT:-/usr/local/bin/gpu-recover.sh}"
VFIO_BDF_CONF="${VFIO_BDF_CONF:-/etc/winvm/vfio-bdfs.conf}"
RESOURCE="vfio-dp/gpu"
GPU_VENDOR="0x10de"          # NVIDIA。换厂商改这里（AMD=0x1002）
MIN_MEMLOCK_KB=67108864      # 直通要求锁定内存 ≥ 单 VM 内存；这里按 64GiB 提示

# 取值型选项统一校验：缺值/空值/值写成另一个选项时立刻退出 2。
# 不校验的话 `shift 2` 在只剩 1 个参数时会失败但不退出，while 循环永远转下去（CI 会永久挂起）。
need_val() {   # $1=选项名  $2=当前剩余参数个数  $3=候选值
  local opt="$1" argc="$2" val="${3:-}"
  if [ "$argc" -lt 2 ] || [ -z "$val" ]; then
    echo "$opt 需要一个值（见 --help）" >&2; exit 2
  fi
  case "$val" in
    -*) echo "$opt 的值不能是另一个选项：${val}（见 --help）" >&2; exit 2 ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    --node) need_val "$1" $# "${2:-}"; NODE_NAME="$2"; shift 2 ;;
    --resource) need_val "$1" $# "${2:-}"; RESOURCE="$2"; shift 2 ;;
    --skip-k8s) SKIP_K8S=1; shift ;;
    --k8s-only) K8S_ONLY=1; shift ;;
    --post-test) POST_TEST=1; shift ;;
    --no-recover) NO_RECOVER=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
if [ "$POST_TEST" = "0" ] && { [ "$NO_RECOVER" = "1" ] || [ "$ASSUME_YES" = "1" ]; }; then
  echo "--no-recover / --yes 只在 --post-test 时有意义（预检模式本来就是只读的）" >&2; exit 2
fi

N_PASS=0; N_WARN=0; N_FAIL=0
declare -a FAILED=()

c_ok=$'\033[32m'; c_warn=$'\033[33m'; c_bad=$'\033[31m'; c_hd=$'\033[1m'; c_off=$'\033[0m'
[ -t 1 ] || { c_ok=""; c_warn=""; c_bad=""; c_hd=""; c_off=""; }

section() { printf '\n%s== %s ==%s\n' "$c_hd" "$1" "$c_off"; }
pass()  { N_PASS=$((N_PASS+1)); printf '%s[PASS]%s %s\n' "$c_ok"  "$c_off" "$1"; }
warn()  { N_WARN=$((N_WARN+1)); printf '%s[WARN]%s %s\n' "$c_warn" "$c_off" "$1";
          [ $# -gt 1 ] && printf '        remediation: %s\n' "$2"; }
fail()  { N_FAIL=$((N_FAIL+1)); FAILED+=("$1"); printf '%s[FAIL]%s %s\n' "$c_bad" "$c_off" "$1";
          [ $# -gt 1 ] && printf '        remediation: %s\n' "$2"; }
info()  { printf '        %s\n' "$1"; }
have()  { command -v "$1" >/dev/null 2>&1; }

KCTL=""
if [ "$SKIP_K8S" -eq 0 ] && have kubectl && kubectl version --request-timeout=5s >/dev/null 2>&1; then
  KCTL="kubectl"
fi

printf '%sWindows GPU 直通节点预检%s  %s\n' "$c_hd" "$c_off" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
printf 'host=%s kernel=%s arch=%s\n' "$(hostname)" "$(uname -r)" "$(uname -m)"
[ "$(id -u)" = "0" ] || [ "$K8S_ONLY" = "1" ] || warn "非 root 运行，部分检查（dmesg/设备节点）可能不准" "用 sudo 或 root 重新执行"

if [ "$K8S_ONLY" = "0" ] && [ "$POST_TEST" = "0" ]; then

# ---------------------------------------------------------------- 1. CPU 虚拟化
section "1. CPU 虚拟化与 KVM"
if grep -qE '(vmx|svm)' /proc/cpuinfo; then
  pass "CPU 支持硬件虚拟化（$(grep -oE 'vmx|svm' /proc/cpuinfo | head -1)）"
else
  fail "CPU 未暴露虚拟化标志 vmx/svm" "裸金属需确认实例规格支持嵌套/硬件虚拟化；ECS 请选用 ebm 系列裸金属实例"
fi

if [ -c /dev/kvm ]; then
  pass "/dev/kvm 存在（$(ls -l /dev/kvm | awk '{print $1, $3":"$4, $(NF-2)":"$(NF-1)}')）"
  if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    pass "/dev/kvm 可读写"
  else
    fail "/dev/kvm 不可读写" "确认 kvm/kvm_intel 或 kvm_amd 模块已加载，且当前用户有权限（容器内需 device cgroup 放行）"
  fi
else
  fail "/dev/kvm 不存在" "modprobe kvm；Intel 平台 modprobe kvm_intel，AMD 平台 modprobe kvm_amd；并写入 /etc/modules-load.d/"
fi

KVM_MODS=$(lsmod | awk '{print $1}' | grep -E '^kvm' | tr '\n' ' ')
if [ -n "$KVM_MODS" ]; then
  pass "KVM 模块已加载：$KVM_MODS"
else
  warn "lsmod 未见 kvm 模块（可能编进内核）" "确认 /dev/kvm 可用即可；否则 modprobe kvm_intel / kvm_amd"
fi

for p in /sys/module/kvm_intel/parameters/nested /sys/module/kvm_amd/parameters/nested; do
  [ -f "$p" ] && info "nested=$(cat "$p")（$(basename "$(dirname "$(dirname "$p")")")）"
done

# ---------------------------------------------------------------- 2. IOMMU
section "2. IOMMU（直通的前提）"
CMDLINE=$(cat /proc/cmdline)
info "cmdline: $CMDLINE"
IOMMU_GROUPS=0
[ -d /sys/kernel/iommu_groups ] && IOMMU_GROUPS=$(find /sys/kernel/iommu_groups -maxdepth 1 -mindepth 1 -type d | wc -l)
if [ "$IOMMU_GROUPS" -gt 0 ]; then
  pass "IOMMU 已启用：/sys/kernel/iommu_groups 共 $IOMMU_GROUPS 组"
else
  fail "IOMMU 未启用（iommu_groups 为空）" \
    "BIOS 打开 VT-d/AMD-Vi；内核 cmdline 加 intel_iommu=on iommu=pt（AMD 平台 amd_iommu=on iommu=pt）后重启"
fi

if echo "$CMDLINE" | grep -qE 'intel_iommu=on|amd_iommu=on'; then
  pass "cmdline 显式开启 IOMMU"
else
  if [ "$IOMMU_GROUPS" -gt 0 ]; then
    warn "cmdline 未显式写 intel_iommu=on/amd_iommu=on，但 iommu_groups 非空（内核默认开启）" \
      "建议显式写入 cmdline，避免换内核后行为变化"
  else
    fail "cmdline 未开启 IOMMU" "grubby --update-kernel=ALL --args='intel_iommu=on iommu=pt' 后重启"
  fi
fi
echo "$CMDLINE" | grep -q 'iommu=pt' && pass "iommu=pt（passthrough 模式，宿主 DMA 走直通映射，性能更好）" \
  || warn "未设置 iommu=pt" "非直通设备走 IOMMU 翻译会有性能损耗，建议加 iommu=pt"

if have dmesg; then
  DM=$(dmesg 2>/dev/null | grep -iE 'DMAR|AMD-Vi|IOMMU' | head -6)
  if [ -n "$DM" ]; then
    pass "dmesg 有 IOMMU 初始化记录"
    printf '%s\n' "$DM" | sed 's/^/        | /'
  else
    warn "dmesg 未见 DMAR/AMD-Vi 记录（可能环形缓冲已覆盖或无权限）" "以 /sys/kernel/iommu_groups 为准；必要时 journalctl -k -b 查看"
  fi
fi

# ---------------------------------------------------------------- 3. VFIO
section "3. VFIO 内核支持"
for m in vfio vfio_pci vfio_iommu_type1; do
  if lsmod | awk '{print $1}' | grep -qx "$m"; then
    pass "模块 $m 已加载"
  elif [ -d "/sys/module/$m" ]; then
    pass "模块 $m 已在内核（built-in 或已加载）"
  else
    if [ "$m" = "vfio_iommu_type1" ] && [ -d /sys/module/vfio_iommu_type1 ] ; then
      pass "模块 $m 已在内核"
    else
      fail "模块 $m 未加载" "modprobe ${m}；持久化：echo $m > /etc/modules-load.d/$m.conf"
    fi
  fi
done
if [ -c /dev/vfio/vfio ]; then
  pass "/dev/vfio/vfio 存在（VFIO 容器接口）"
else
  fail "/dev/vfio/vfio 不存在" "modprobe vfio-pci；容器内该节点必须由 device plugin 或 device cgroup 放行"
fi
VFIO_DEVS=""
for n in /dev/vfio/[0-9]*; do
  [ -c "$n" ] && VFIO_DEVS="$VFIO_DEVS $(basename "$n")"
done
VFIO_DEVS="${VFIO_DEVS# }"
if [ -n "$VFIO_DEVS" ]; then
  pass "已存在 VFIO group 设备节点：${VFIO_DEVS}（说明已有卡绑定 vfio-pci）"
else
  warn "暂无 /dev/vfio/<group> 节点，说明还没有卡绑定到 vfio-pci" \
    "按「启动时预绑」流程把目标卡交给 vfio-pci 后会自动出现"
fi

# ---------------------------------------------------------------- 4. GPU 枚举与隔离
section "4. GPU 枚举、驱动绑定与 IOMMU 隔离"
GPUS=""
if have lspci; then
  GPUS=$(lspci -Dn | awk -v v="${GPU_VENDOR#0x}" '$2 ~ /^03/ && $0 ~ v":" {print $1}')
fi
if [ -z "$GPUS" ]; then
  for d in /sys/bus/pci/devices/*; do
    [ -f "$d/vendor" ] || continue
    [ "$(cat "$d/vendor")" = "$GPU_VENDOR" ] || continue
    case "$(cat "$d/class")" in 0x0300*|0x0302*) GPUS="$GPUS $(basename "$d")";; esac
  done
fi
GPUS=$(echo "$GPUS" | tr ' ' '\n' | grep -v '^$' | sort -u)
if [ -z "$GPUS" ]; then
  fail "未发现 GPU（vendor=$GPU_VENDOR class=03xx）" "确认实例规格含 GPU；lspci -Dnn 手工核对"
else
  pass "发现 $(echo "$GPUS" | wc -l | tr -d ' ') 张 GPU"
fi

N_VFIO=0; N_NVIDIA=0; N_OTHER=0
printf '        %-14s %-12s %-6s %-8s %s\n' BDF DRIVER GROUP OVERRIDE GROUP_MEMBERS
for bdf in $GPUS; do
  d="/sys/bus/pci/devices/$bdf"
  drv="none"; [ -L "$d/driver" ] && drv=$(basename "$(readlink "$d/driver")")
  grp="-"; members="-"
  if [ -L "$d/iommu_group" ]; then
    grp=$(basename "$(readlink "$d/iommu_group")")
    members=$(ls "/sys/kernel/iommu_groups/$grp/devices" 2>/dev/null | tr '\n' ',' | sed 's/,$//')
  fi
  ov="n/a"; [ -f "$d/driver_override" ] && ov=$(cat "$d/driver_override")
  printf '        %-14s %-12s %-6s %-8s %s\n' "$bdf" "$drv" "$grp" "$ov" "$members"
  case "$drv" in
    vfio-pci) N_VFIO=$((N_VFIO+1)) ;;
    nvidia)   N_NVIDIA=$((N_NVIDIA+1)) ;;
    *)        N_OTHER=$((N_OTHER+1)) ;;
  esac
  if [ "$grp" = "-" ]; then
    fail "$bdf 没有 IOMMU group，无法直通" "开启 IOMMU 后重启"
  elif [ "$members" != "$bdf" ]; then
    warn "$bdf 的 IOMMU group $grp 含多个设备（${members}）" \
      "同组设备必须一起直通给同一个 VM，否则隔离不成立；如需拆分检查 BIOS ACS 支持，勿盲目使用 pcie_acs_override"
  fi
  if [ ! -f "$d/driver_override" ]; then
    fail "$bdf 不支持 driver_override" "升级内核（≥4.x 普遍支持）；否则只能用 vfio-pci.ids 按厂商 ID 绑定（会绑走同型号全部卡）"
  fi
done
[ "$N_VFIO" -gt 0 ] && pass "已绑定 vfio-pci 的 GPU：$N_VFIO 张（可直通）" \
  || warn "当前没有 GPU 绑定 vfio-pci" "按「启动时预绑」把目标卡交给 vfio-pci（详见对客文档）"
[ "$N_NVIDIA" -gt 0 ] && info "仍绑定 nvidia 的 GPU：$N_NVIDIA 张（这些卡只能给普通 GPU 容器用，不能直通）"
[ "$N_OTHER" -gt 0 ] && warn "有 $N_OTHER 张 GPU 未绑定任何驱动" "确认是否被 blacklist 拦下但未预绑；nvidia-smi -L 与 lspci -k 对照"

if have nvidia-smi; then
  NV=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1)
  if [ -n "$NV" ]; then
    pass "宿主 NVIDIA 驱动版本 ${NV}（nvidia-smi 可见 $(nvidia-smi -L 2>/dev/null | wc -l | tr -d ' ') 张）"
  else
    warn "nvidia-smi 无输出" "若整机所有卡都直通给 VM，属预期；否则检查驱动安装"
  fi
else
  info "未安装 nvidia-smi（全直通场景非必需）"
fi

# ---------------------------------------------------------------- 5. 运行时换绑可行性
section "5. 运行时换绑可行性（是否有进程常驻持卡）"
HOLDERS=""
for p in /proc/[0-9]*; do
  pid=${p#/proc/}
  for fd in "$p"/fd/*; do
    tgt=$(readlink "$fd" 2>/dev/null) || continue
    case "$tgt" in
      /dev/nvidia[0-9]*) HOLDERS="$HOLDERS $pid:$(cat "$p/comm" 2>/dev/null)"; break ;;
    esac
  done
done
if [ -n "$HOLDERS" ]; then
  warn "有进程常驻持有 /dev/nvidia* 设备节点：$(echo "$HOLDERS" | sed 's/^ //')" \
    "这些卡运行时 unbind 会阻塞（nv_pci_remove 等 usage_count 归零）。请改用「启动时预绑」：先于 nvidia 驱动加载把目标卡交给 vfio-pci"
  info "常见持卡者：dcgm-exporter、GPU 健康巡检、GPU 监控/快照类 DaemonSet、nvidia-persistenced"
else
  pass "没有进程常驻持有 /dev/nvidia* 设备节点，具备运行时换绑条件"
fi
if echo "$CMDLINE" | grep -q 'modprobe.blacklist=.*nvidia'; then
  pass "cmdline 已 blacklist nvidia 模块（避免 udev 抢先加载，配合启动时预绑）"
  info "注意：blacklist 后需由预绑脚本在绑好 vfio-pci 之后再 modprobe nvidia，其余卡才能给普通 GPU 负载用"
else
  warn "cmdline 未 blacklist nvidia" "若走启动时预绑，建议加 modprobe.blacklist=nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm，由预绑脚本收尾加载"
fi

# ---------------------------------------------------------------- 6. 内存 / memlock / 大页
section "6. 内存、锁定内存与大页"
MEMTOTAL_KB=$(awk '/MemTotal/{print $2}' /proc/meminfo)
MEMAVAIL_KB=$(awk '/MemAvailable/{print $2}' /proc/meminfo)
info "MemTotal=$((MEMTOTAL_KB/1024/1024))GiB MemAvailable=$((MEMAVAIL_KB/1024/1024))GiB"
[ "$MEMAVAIL_KB" -ge 33554432 ] && pass "可用内存 ≥32GiB，够起一台 32GiB 的 Windows VM" \
  || warn "可用内存 <32GiB" "调小 VM 内存或释放宿主内存；VM 内存需常驻锁定"

ML=$(ulimit -l)
if [ "$ML" = "unlimited" ]; then
  pass "当前 shell memlock=unlimited"
elif [ "$ML" -ge "$MIN_MEMLOCK_KB" ] 2>/dev/null; then
  pass "当前 shell memlock=${ML}KB"
else
  warn "当前 shell memlock=${ML}KB，直通需要锁定 VM 全部内存" \
    "宿主：/etc/security/limits.conf 加 '* soft memlock unlimited' / '* hard memlock unlimited'；容器：Pod 加 IPC_LOCK/SYS_RESOURCE 能力并在启动脚本 ulimit -l unlimited"
fi
HP1G=$(awk '/HugePages_Total/{print $2}' /sys/devices/system/node/node*/hugepages/hugepages-1048576kB/nr_hugepages 2>/dev/null | paste -sd+ - | bc 2>/dev/null || echo 0)
info "1GiB 大页总数=${HP1G:-0}（非必需；用大页可降低 EPT 开销，但会占用宿主内存）"

# ---------------------------------------------------------------- 7. 虚拟化用户态组件
section "7. QEMU / OVMF（宿主侧，容器化部署可忽略）"
if have qemu-system-x86_64; then
  pass "qemu-system-x86_64 $(qemu-system-x86_64 --version 2>/dev/null | head -1 | awk '{print $4}')"
else
  info "宿主未装 QEMU。若用容器镜像自带 QEMU（推荐），此项可忽略"
fi
OVMF=$(ls /usr/share/OVMF/OVMF_CODE*.fd /usr/share/edk2/ovmf/OVMF_CODE*.fd 2>/dev/null | head -1)
[ -n "$OVMF" ] && pass "OVMF 固件存在：$OVMF" || info "宿主未见 OVMF 固件；容器镜像内需自带 OVMF_CODE/OVMF_VARS"
fi   # ---- 宿主检查结束（--k8s-only 时整段跳过）----

# ---------------------------------------------------------------- 后检：卡健康与自动恢复
if [ "$POST_TEST" = "1" ]; then
  section "后检：直通 GPU 健康状态"
  if [ "$NO_RECOVER" = "1" ]; then
    info "模式：只判不修（--no-recover）——全程只读，不会调用恢复脚本"
  elif [ "$ASSUME_YES" = "1" ]; then
    info "模式：已授权破坏性恢复（--post-test --yes）——异常卡会走 unbind/写寄存器/重枚举"
  else
    info "模式：只读校验；发现异常会先打印恢复动作并要求确认，未确认不做任何写操作"
  fi
  if [ ! -f "$VFIO_BDF_CONF" ]; then
    fail "找不到 $VFIO_BDF_CONF" "用 VFIO_BDF_CONF 指定要检查的 BDF 列表文件"
    printf 'RESULT=FAILED\n'; exit 1
  fi
  BAD=""
  check_gpu() {
    local bdf="$1" d="/sys/bus/pci/devices/$1" drv grp node bad="" cmp
    [ -d "$d" ] || { echo "        $bdf MISSING 不在 PCI 总线上"; return 1; }
    drv="$(basename "$(readlink "$d/driver" 2>/dev/null)" 2>/dev/null || echo '')"
    grp="$(basename "$(readlink "$d/iommu_group" 2>/dev/null)" 2>/dev/null || echo '')"
    [ "$(cat "$d/vendor" 2>/dev/null)" = "$GPU_VENDOR" ] || bad="$bad vendor不是GPU(占位设备?)"
    [ "$drv" = "vfio-pci" ] || bad="$bad driver=${drv:-none}"
    node="/dev/vfio/$grp"
    [ -c "$node" ] || bad="$bad 缺$node"
    if [ -n "$grp" ]; then
      for m in /sys/kernel/iommu_groups/"$grp"/devices/*; do
        mb="$(basename "$m")"; [ "$mb" = "$bdf" ] && continue
        md="$(basename "$(readlink "/sys/bus/pci/devices/$mb/driver" 2>/dev/null)" 2>/dev/null || echo '')"
        case "$md" in ''|vfio-pci|pci-stub) ;; *) bad="$bad group内${mb}绑在$md" ;; esac
      done
    fi
    # BAR 判据（与设备插件 Go 侧统一）：resource 行「flags 非 0 且 start 为 0」= 已实现但未分配，
    # **不看 end**（start=end=0 但 flags 非 0 同样算坏）
    if awk 'NR<=6 && $3!="0x0000000000000000" && $1=="0x0000000000000000" {bad=1} END{exit !bad}' "$d/resource" 2>/dev/null; then
      bad="$bad BAR未分配"
    fi
    if have lspci && have python3; then
      # 只与「本卡自己支持的最大档位」比较，不写死容量；读不到档位只 WARN，绝不判坏
      cmp="$(BDF="$bdf" python3 - <<'PY'
import os, re, subprocess
out = subprocess.run(["lspci", "-s", os.environ["BDF"], "-vvv"], capture_output=True, text=True).stdout
m = re.search(r"Physical Resizable BAR\s*\n\s*BAR \d+: current size: ([0-9]+)([MGTP]B), supported: ([^\n]+)", out)
if not m:
    print("none 无 Physical Resizable BAR 能力或读不到档位"); raise SystemExit(0)
unit = {"MB": 1, "GB": 1024, "TB": 1024**2, "PB": 1024**3}
if m.group(2) not in unit:
    print("unknown 无法识别的当前档位单位 %s" % m.group(2)); raise SystemExit(0)
cur = int(m.group(1)) * unit[m.group(2)]
vals = [int(v) * unit[u] for v, u in re.findall(r"([0-9]+)([MGTP]B)", m.group(3)) if u in unit]
if not vals:
    print("unknown supported 档位列表为空或单位无法识别"); raise SystemExit(0)
mx = max(vals)
print("%s 当前档位=%dMB 本卡最大支持档位=%dMB" % ("small" if cur < mx else "ok", cur, mx))
PY
)"
      case "${cmp%% *}" in
        small) bad="$bad ReBAR档位小于本卡最大支持档位" ;;
        ok)    : ;;
        *)     echo "        $bdf WARN 无法推导 ReBAR 档位（${cmp#* }）→ 只按 BAR 地址判据判定" ;;
      esac
    else
      echo "        $bdf WARN 缺少 lspci/python3，跳过 ReBAR 档位校验（不据此判坏）"
    fi
    if [ -n "$bad" ]; then echo "        $bdf BAD:$bad"; return 1; fi
    echo "        $bdf OK driver=vfio-pci group=$grp BAR已分配"
    return 0
  }
  while read -r bdf _; do
    case "$bdf" in ''|'#'*) continue ;; esac
    check_gpu "$bdf" || BAD="$BAD $bdf"
  done < "$VFIO_BDF_CONF"
  if [ -z "$BAD" ]; then
    pass "后检通过：所有直通卡健康"
    printf 'RESULT=PASS\n'; exit 0
  fi
  warn "后检发现异常卡：$BAD" "先确认这些卡没有业务在用，再决定是否恢复"
  if [ "$NO_RECOVER" = "1" ]; then
    fail "只判不修模式（--no-recover）：未执行任何恢复动作" \
      "先看动作：bash $RECOVER_SCRIPT --dry-run；确认卡空闲后再 --apply（需二次确认）"
    printf 'RESULT=FAILED\n'; exit 1
  fi
  if [ ! -x "$RECOVER_SCRIPT" ]; then
    fail "找不到恢复脚本 $RECOVER_SCRIPT" "用 RECOVER_SCRIPT 指定 gpu-recover.sh 路径"
    printf 'RESULT=FAILED\n'; exit 1
  fi
  info "将执行的破坏性动作（由 $RECOVER_SCRIPT 实施）：unbind 驱动 / 写 driver_override /"
  info "  drivers_probe / setpci 写 ReBAR 档位 / remove + rescan / 解绑上游 PCI 桥"
  info "  目标卡：$BAD"
  if [ "$ASSUME_YES" != "1" ]; then
    if [ ! -t 0 ]; then
      fail "非交互环境未授权恢复：未做任何写操作" "确认卡空闲后加 --yes，或用 --no-recover 只判不修"
      printf 'RESULT=FAILED\n'; exit 1
    fi
    printf '输入 yes 授权破坏性恢复，其它输入取消: '
    read -r ans
    if [ "$ans" != "yes" ]; then
      fail "已取消恢复：未做任何写操作" "需要恢复时重跑并确认，或改用 --no-recover 只判不修"
      printf 'RESULT=FAILED\n'; exit 1
    fi
  fi
  info "执行 $RECOVER_SCRIPT --apply --yes"
  bash "$RECOVER_SCRIPT" --apply --yes || true
  sleep 5
  STILL=""
  for bdf in $BAD; do check_gpu "$bdf" || STILL="$STILL $bdf"; done
  if [ -z "$STILL" ]; then
    pass "恢复后复验通过"
    printf 'RESULT=RECOVERED\n'; exit 0
  fi
  fail "恢复后仍异常：$STILL" "把该卡从预绑列表移出并标记不可用，避免调度到它；择机维护窗口重启节点"
  printf 'RESULT=FAILED\n'; exit 1
fi

# ---------------------------------------------------------------- 8. Kubernetes 侧
if [ -n "$KCTL" ]; then
  section "8. Kubernetes 节点与存储"
  if [ -z "$NODE_NAME" ]; then
    NODE_NAME=$($KCTL get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' 2>/dev/null \
      | awk -v h="$(hostname)" '$0 ~ h {print $1; exit}')
    [ -z "$NODE_NAME" ] && NODE_NAME=$(hostname)
  fi
  info "NodeName=$NODE_NAME  ResourceName=$RESOURCE"
  NJ=$($KCTL get node "$NODE_NAME" -o json 2>/dev/null)
  if [ -z "$NJ" ]; then
    fail "kubectl 查不到节点 $NODE_NAME" "确认 KUBECONFIG 正确，或用 --node 指定节点名"
  else
    echo "$NJ" | python3 -c '
import json,sys
n=json.load(sys.stdin)
cap=n["status"]["capacity"]; alloc=n["status"]["allocatable"]
lab=n["metadata"]["labels"]
def kv(d):
    return " ".join(k+"="+str(v) for k,v in d.items() if "gpu" in k.lower()) or "<none>"
print("        capacity   : "+kv(cap))
print("        allocatable: "+kv(alloc))
print("        ack.node.gpu.schedule="+lab.get("ack.node.gpu.schedule","<none>"))
print("        zone="+lab.get("topology.kubernetes.io/zone","<none>"))
t=n["spec"].get("taints",[])
ts=", ".join(x["key"]+"="+str(x.get("value",""))+":"+x["effect"] for x in t) if t else "<none>"
print("        taints: "+ts)
print("        unschedulable="+str(n["spec"].get("unschedulable",False)))
' 2>/dev/null || warn "解析节点 JSON 失败（需要 python3）" "手工执行 kubectl describe node $NODE_NAME"

    RCAP=$($KCTL get node "$NODE_NAME" -o jsonpath="{.status.capacity.$(echo "$RESOURCE" | sed 's|/|\\/|g')}" 2>/dev/null)
    if [ -n "$RCAP" ] && [ "$RCAP" != "0" ]; then
      pass "节点已上报直通资源 $RESOURCE=$RCAP"
      if [ "$K8S_ONLY" = "1" ]; then
        info "--k8s-only 模式不校验实际卡数，请在节点上跑宿主检查对照"
      elif [ "$RCAP" = "$N_VFIO" ]; then
        pass "上报数量与 vfio-pci 实际卡数一致（${N_VFIO}）"
      else
        warn "上报 $RCAP 与实际 vfio 卡数 $N_VFIO 不一致" "检查 device plugin 日志与发现逻辑；必要时重启 device plugin Pod"
      fi
    else
      fail "节点未上报 ${RESOURCE}（或为 0）" "部署 vfio 设备插件 DaemonSet，确认其 nodeSelector 命中本节点且已注册成功"
    fi

    CSID=$($KCTL get csidrivers -o name 2>/dev/null | grep -c diskplugin.csi.alibabacloud.com)
    [ "$CSID" -ge 1 ] && pass "CSI 驱动 diskplugin.csi.alibabacloud.com 已注册" \
      || fail "未发现阿里云云盘 CSI 驱动" "在 ACK 控制台安装 csi-plugin/csi-provisioner 组件"
    SC=$($KCTL get sc -o name 2>/dev/null | grep -cE 'alicloud-disk')
    [ "$SC" -ge 1 ] && pass "存在云盘 StorageClass（$($KCTL get sc -o name 2>/dev/null | grep -E 'alicloud-disk' | sed 's|storageclass.storage.k8s.io/||' | tr '\n' ' ')）" \
      || fail "没有云盘 StorageClass" "创建 alicloud-disk-essd / alicloud-disk-topology-alltype"
    VSC=$($KCTL get volumesnapshotclasses.snapshot.storage.k8s.io -o name 2>/dev/null | wc -l | tr -d ' ')
    [ "$VSC" -ge 1 ] && pass "存在 VolumeSnapshotClass（克隆盘的前提）" \
      || fail "没有 VolumeSnapshotClass" "安装 snapshot-controller 并创建 alibabacloud-disk-snapshot"
    CRD=$($KCTL get crd volumesnapshots.snapshot.storage.k8s.io -o name 2>/dev/null | wc -l | tr -d ' ')
    [ "$CRD" -ge 1 ] && pass "VolumeSnapshot CRD 已安装" || fail "缺少 VolumeSnapshot CRD" "安装 external-snapshotter CRD 与 controller"
    ZONE=$($KCTL get node "$NODE_NAME" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}' 2>/dev/null)
    info "节点可用区 ${ZONE}：云盘/快照必须与节点同可用区，否则 Pod 会一直 Pending"
  fi
else
  section "8. Kubernetes 侧（已跳过）"
  info "未检测到可用 kubectl 或指定了 --skip-k8s。请在有 kubeconfig 的机器上补跑，或手工核对：节点资源上报、CSI、StorageClass、VolumeSnapshotClass。"
fi

# ---------------------------------------------------------------- 汇总
section "汇总"
printf 'PASS=%d  WARN=%d  FAIL=%d\n' "$N_PASS" "$N_WARN" "$N_FAIL"
if [ "$N_FAIL" -gt 0 ]; then
  printf '%s不满足直通条件%s，先修复以下 FAIL：\n' "$c_bad" "$c_off"
  for f in "${FAILED[@]}"; do printf '  - %s\n' "$f"; done
  exit 1
fi
if [ "$N_WARN" -gt 0 ]; then
  printf '%s基本满足条件%s，但有 %d 条 WARN 建议处理（见上文 remediation）。\n' "$c_warn" "$c_off" "$N_WARN"
else
  printf '%s全部通过%s，可以按对客文档部署。\n' "$c_ok" "$c_off"
fi
exit 0
