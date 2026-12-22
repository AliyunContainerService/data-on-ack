#!/usr/bin/env bash
# gpu-recover.sh — 诊断「应该在 vfio-pci 上但掉了」的 GPU，按需分级恢复（不重启节点）
#
# 适用场景：虚拟机被强制终止后，个别 GPU 可能出现 PCIe 掉链并被宿主重新枚举，
# 表现为驱动绑定丢失（`driver` 为空或变回 nvidia），IOMMU group 号变化甚至与上游桥合并。
# dmesg 里能看到 `pciehp ... Link Down / Card not present`、`vfio_bar_restore: reset recovery`。
#
# 模式分区（默认只读；破坏性恢复必须显式开关 + 二次确认）：
#   （无参数）      只读诊断：逐卡打印 driver/group/BAR/ReBAR 结论与 PLAN 动作，不写任何 sysfs。
#   --dry-run       只读诊断，并把恢复动作逐条打印为 DRY: 行，便于审阅。
#   --apply         执行破坏性恢复：unbind、driver_override、drivers_probe、setpci 写 ReBAR 档位、
#                   remove + rescan、解绑上游桥。需二次确认：交互终端输入 yes，或显式加 --yes。
#   --apply --yes   非交互（流水线）执行，跳过提问；使用前请自行确认这些卡没有业务在用。
#   --help          打印本说明，不做任何写操作。
#
# 判坏与安全边界：
#   - BAR 判据与设备插件 Go 侧一致：`resource` 行「flags 非 0 且 start 为 0」= 已实现但未分配 = 坏；
#   - Resizable BAR 只与**本卡自己支持的最大档位**比较，不写死任何容量（不同型号 BAR1 差异很大）；
#     读不到 ReBAR 能力/档位时只 WARN，**绝不**据此判坏，也不会触发破坏性恢复；
#   - 有进程持卡（/dev/nvidia0、/dev/nvidia1 … 或 /dev/vfio/<group>）时拒绝换绑（运行时 unbind 会死锁），只报告不动手；
#   - 单卡失败不影响其余卡；恢复后逐卡复验 driver=vfio-pci 且 /dev/vfio/<group> 存在。
#
# 用法：sudo bash gpu-recover.sh [--dry-run | --apply [--yes] | --help]
# 配置：VFIO_BDF_CONF（默认 /etc/winvm/vfio-bdfs.conf），一行一个 BDF，# 开头为注释；
#       BDF 用 `lspci -Dnn` 在本机查，不要照抄别处的地址。
# 退出码：0 = 全部健康；1 = 存在异常卡（只读模式下表示「诊断发现问题」）；2 = 参数/确认/配置错误。
# 长期方案是开机预绑（vfio-prebind.sh），本脚本只是运维补救手段。
# 本脚本刻意不使用 set -e：逐卡诊断必须跑完所有卡；每条 sysfs 写入都显式检查返回值并记 FAIL。
set -uo pipefail

CONF="${VFIO_BDF_CONF:-/etc/winvm/vfio-bdfs.conf}"
APPLY=0
DRY=0
ASSUME_YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    --dry-run) DRY=1; shift ;;
    --apply) APPLY=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    *) echo "unknown arg: $1（支持 --dry-run / --apply / --yes / --help）" >&2; exit 2 ;;
  esac
done
if [ "$APPLY" = "1" ] && [ "$DRY" = "1" ]; then
  echo "--apply 与 --dry-run 互斥：前者执行写操作，后者只打印动作" >&2; exit 2
fi
if [ "$ASSUME_YES" = "1" ] && [ "$APPLY" = "0" ]; then
  echo "--yes 只在 --apply 时有意义（默认模式本来就是只读的）" >&2; exit 2
fi
[ -f "$CONF" ] || { echo "缺少配置 ${CONF}（用 VFIO_BDF_CONF 指定 BDF 列表文件）" >&2; exit 2; }

BDFS=()
while read -r bdf _; do
  case "$bdf" in ''|'#'*) continue ;; esac
  BDFS+=("$bdf")
done < "$CONF"
if [ "${#BDFS[@]}" -eq 0 ]; then echo "配置 $CONF 里没有 BDF" >&2; exit 2; fi

# 二次确认：先把将执行的动作与目标卡打印清楚，再要求显式同意。
if [ "$APPLY" = "1" ] && [ "$ASSUME_YES" != "1" ]; then
  echo "!! 破坏性恢复：可能对下列卡执行 unbind / driver_override / drivers_probe /"
  echo "!! setpci 写 Resizable BAR 控制寄存器 / remove + rescan / 解绑上游 PCI 桥"
  printf '   %s\n' "${BDFS[@]}"
  echo "   请确认这些卡当前没有业务在用。本脚本的保护与例外："
  echo "   - 有进程持有 /dev/nvidia<minor> 或 /dev/vfio/<group> 的卡：拒绝换绑，跳过并记 FAIL；"
  echo "   - unbind 超时（25s）的卡：跳过并记 FAIL，不再对它做 remove/rescan（可能已是半移除态）。"
  if [ ! -t 0 ]; then
    echo "非交互环境无法二次确认：请显式加 --yes，或先用 --dry-run 审阅动作。" >&2; exit 2
  fi
  printf '输入 yes 继续，其它输入取消: '
  read -r ans
  if [ "$ans" != "yes" ]; then echo "已取消，未做任何写操作"; exit 2; fi
fi

# run 接收一段 shell 片段：只读/dry-run 时只打印，--apply 时才执行。
# 片段里含重定向（写 sysfs），必须交给 shell 解释，故此处有意使用 eval。
# shellcheck disable=SC2294
run() {
  if [ "$APPLY" != "1" ]; then
    if [ "$DRY" = "1" ]; then echo "DRY: $*"; else echo "PLAN: $*"; fi
    return 0
  fi
  eval "$@"
}
# 只有真正执行恢复时才需要等待硬件稳定；只读诊断不 sleep。
pause() { if [ "$APPLY" = "1" ]; then sleep "$1"; fi; }

holders_of() {   # $1=设备节点绝对路径（/dev/nvidia0、/dev/vfio/<group> …）；只读 /proc 找出持有它的进程
  local dev="$1" out="" p fd tgt
  for p in /proc/[0-9]*; do
    for fd in "$p"/fd/*; do
      tgt=$(readlink "$fd" 2>/dev/null) || continue
      if [ "$tgt" = "$dev" ]; then
        out="$out ${p#/proc/}:$(cat "$p/comm" 2>/dev/null)"
        break
      fi
    done
  done
  echo "$out"
}

# rebar_state <BDF>：输出 "<ok|small|none|unknown> 说明"。只读 lspci，不写寄存器。
rebar_state() {
  if ! command -v python3 >/dev/null 2>&1 || ! command -v lspci >/dev/null 2>&1; then
    echo "unknown 缺少 python3 或 lspci，无法推导本卡档位"
    return 0
  fi
  BDF="$1" python3 - <<'PY'
import os, re, subprocess
bdf = os.environ["BDF"]
try:
    out = subprocess.run(["lspci", "-s", bdf, "-vvv"], capture_output=True, text=True).stdout
except OSError as e:
    print("unknown lspci 执行失败: %s" % e); raise SystemExit(0)
m = re.search(r"Physical Resizable BAR\s*\n\s*BAR \d+: current size: ([0-9]+)([MGTP]B), supported: ([^\n]+)", out)
if not m:
    print("none 无 Physical Resizable BAR 能力，或 lspci 未给出档位")
    raise SystemExit(0)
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
}

FAIL=0
for bdf in "${BDFS[@]}"; do
  d="/sys/bus/pci/devices/$bdf"
  if [ ! -d "$d" ]; then
    echo "== $bdf MISSING 不在 PCI 总线上"
    run "echo 1 > /sys/bus/pci/rescan" || { echo "   FAIL 写 rescan 失败"; FAIL=1; continue; }
    pause 6
    if [ ! -d "$d" ]; then
      if [ "$APPLY" = "1" ]; then
        echo "   FAIL 仍不在 PCI 总线上，需要维护窗口重启节点"
      else
        echo "   BAD 仍不在 PCI 总线上（只读诊断：加 --apply 才会 rescan）"
      fi
      FAIL=1; continue
    fi
  fi

  # 掉链后该槽位可能被平台固件替换成占位设备（vendor/class 不是 GPU）。
  # 此时光靠 driver_override 绑不出可用的卡，只能试着把上游桥移除再重新扫描。
  # 注意：占位设备的**软件恢复成功率低**（实测多数无效），失败即安排维护窗口重启，不要反复折腾在用的卡。
  vendor="$(cat "$d/vendor" 2>/dev/null || echo '')"
  class="$(cat "$d/class" 2>/dev/null || echo '')"
  if [ "$vendor" != "0x10de" ] || { [ "${class:0:6}" != "0x0300" ] && [ "${class:0:6}" != "0x0302" ]; }; then
    echo "== $bdf 占位/异常设备 vendor=$vendor class=$class"
    up="$(basename "$(dirname "$(readlink -f "$d")")")"
    echo "   上游桥 = $up"
    echo "   注意：占位设备软件恢复成功率低（实测多数无效）；若 rescan 后仍不是真卡，请安排维护窗口重启节点"
    run "echo 1 > /sys/bus/pci/devices/$up/remove" || { echo "   FAIL 移除上游桥 $up 失败"; FAIL=1; continue; }
    pause 3
    run "echo 1 > /sys/bus/pci/rescan" || { echo "   FAIL 写 rescan 失败"; FAIL=1; continue; }
    pause 6
    if [ "$APPLY" != "1" ]; then
      echo "   BAD 占位设备（只读诊断：加 --apply 才会移除上游桥并重新扫描）"; FAIL=1; continue
    fi
    vendor="$(cat "$d/vendor" 2>/dev/null || echo '')"
    class="$(cat "$d/class" 2>/dev/null || echo '')"
    if [ "$vendor" != "0x10de" ]; then
      echo "   FAIL 重新扫描后仍是 vendor=$vendor class=${class}，需要维护窗口重启节点"
      FAIL=1; continue
    fi
    echo "   真卡已回来 vendor=$vendor class=$class"
  fi

  drv="$(basename "$(readlink "$d/driver" 2>/dev/null)" 2>/dev/null || echo '')"
  grp="$(basename "$(readlink "$d/iommu_group" 2>/dev/null)" 2>/dev/null || echo '')"
  echo "== $bdf driver=${drv:-none} group=${grp:-none}"

  # BAR 判据（与设备插件 Go 侧统一）：resource 每行是 start end flags，
  # 「flags 非 0 且 start 为 0」= BAR 已实现但地址未分配 = 坏，**不看 end**
  # （start=end=0 但 flags 非 0 同样算坏）。前 6 行对应 BAR0..BAR5。
  bar_bad=0
  if [ ! -r "$d/resource" ]; then
    echo "   WARN 读不到 $d/resource，跳过 BAR 地址判据"
  elif awk 'NR<=6 && $3!="0x0000000000000000" && $1=="0x0000000000000000" {bad=1} END{exit !bad}' "$d/resource" 2>/dev/null; then
    echo "   BAD BAR 未分配（flags 非 0 但 start 为 0）"
    bar_bad=1
  fi

  # ReBAR：只跟本卡支持的最大档位比，读不到就只 WARN，绝不把健康卡判坏。
  rebar="$(rebar_state "$bdf")"
  case "${rebar%% *}" in
    small) echo "   BAD Resizable BAR 档位偏小（${rebar#* }）；直通需要满档"; bar_bad=1 ;;
    ok)    echo "   ReBAR ${rebar#* }" ;;
    *)     echo "   WARN 无法推导 ReBAR 档位（${rebar#* }）→ 只按 BAR 地址判据判定，不据此判坏" ;;
  esac

  if [ "$bar_bad" = "1" ]; then
    echo "   恢复路径：解绑驱动 → 写 ReBAR 到本卡最大档位 → remove + rescan"
    if [ "$drv" = "nvidia" ]; then
      minor="$(sed -n 's/^Device Minor: *//p' "/proc/driver/nvidia/gpus/$bdf/information" 2>/dev/null)"
      h="$(holders_of "/dev/nvidia${minor}")"
      if [ -n "$h" ]; then
        echo "   REFUSE 有进程持有 /dev/nvidia$minor:${h}，先释放再恢复"; FAIL=1; continue
      fi
      run "timeout 25 bash -c 'echo $bdf > /sys/bus/pci/drivers/nvidia/unbind'" \
        || { echo "   FAIL unbind nvidia 失败或超时"; FAIL=1; continue; }
    elif [ "$drv" = "vfio-pci" ]; then
      if [ -n "$grp" ]; then
        h="$(holders_of "/dev/vfio/${grp}")"
        if [ -n "$h" ]; then
          echo "   REFUSE 有进程持有 /dev/vfio/${grp}:${h}（VM 可能还在跑），先释放再恢复"; FAIL=1; continue
        fi
      fi
      run "timeout 25 bash -c 'echo $bdf > /sys/bus/pci/drivers/vfio-pci/unbind'" \
        || { echo "   FAIL unbind vfio-pci 失败或超时，跳过该卡（不再 remove/rescan）"; FAIL=1; continue; }
    fi
    if [ "$APPLY" = "1" ]; then
      if ! BDF="$bdf" python3 - <<'PY'
import os, re, subprocess
bdf = os.environ["BDF"]
out = subprocess.run(["lspci", "-s", bdf, "-vvv"], capture_output=True, text=True).stdout
m = re.search(r"Capabilities: \[([0-9a-f]+) v\d\] Physical Resizable BAR", out)
if not m:
    print("   没有 Physical Resizable BAR 能力，跳过档位调整（不判坏）")
    raise SystemExit(0)
off = int(m.group(1), 16)
def rd(o):
    r = subprocess.run(["setpci", "-s", bdf, "%#x.l" % o], capture_output=True, text=True)
    if r.returncode != 0 or not r.stdout.strip():
        raise SystemExit("   读 ReBAR 寄存器失败: %s" % r.stderr.strip())
    return int(r.stdout.strip(), 16)
cap = rd(off + 4)
sizes = [n for n in range(0, 28) if cap & (1 << (n + 4))]
if not sizes:
    print("   读不到支持的档位，跳过档位调整（不判坏）")
    raise SystemExit(0)
n = max(sizes)
ctrl = rd(off + 8)
new = (ctrl & 0xFF) | (n << 8)
if new == ctrl:
    print("   ReBAR 已是本卡最大档位，无需写寄存器")
    raise SystemExit(0)
w = subprocess.run(["setpci", "-s", bdf, "%#x.l=%#x" % (off + 8, new)], capture_output=True, text=True)
if w.returncode != 0:
    raise SystemExit("   写 ReBAR 控制寄存器失败: %s" % w.stderr.strip())
print("   ReBAR 档位设为 1MB<<%d = %dGB（ctrl %#x -> %#x）" % (n, (1 << n) // 1024, ctrl, new))
PY
      then
        echo "   FAIL 调整 ReBAR 档位失败，跳过 remove/rescan"; FAIL=1; continue
      fi
      if ! echo 1 > "$d/remove"; then echo "   FAIL 写 $d/remove 失败"; FAIL=1; continue; fi
      pause 3
      if ! echo 1 > /sys/bus/pci/rescan; then echo "   FAIL 写 rescan 失败"; FAIL=1; continue; fi
      pause 8
    else
      run "setpci -s $bdf <ReBAR_CTRL>=<本卡最大支持档位>  # 档位由 lspci capability 推导"
      run "echo 1 > $d/remove"
      run "echo 1 > /sys/bus/pci/rescan"
    fi
    drv="$(basename "$(readlink "$d/driver" 2>/dev/null)" 2>/dev/null || echo '')"
  fi

  if [ "$drv" != "vfio-pci" ]; then
    if [ "$drv" = "nvidia" ]; then
      minor="$(sed -n 's/^Device Minor: *//p' "/proc/driver/nvidia/gpus/$bdf/information" 2>/dev/null)"
      if [ -n "$minor" ]; then
        h="$(holders_of "/dev/nvidia${minor}")"
        if [ -n "$h" ]; then
          echo "   REFUSE 有进程持有 /dev/nvidia$minor:$h"
          echo "   → 运行时换绑会死锁。请改用开机预绑，或先让这些进程释放该卡。"
          FAIL=1; continue
        fi
      fi
      run "echo vfio-pci > $d/driver_override" || { echo "   FAIL 写 driver_override 失败"; FAIL=1; continue; }
      run "timeout 25 bash -c 'echo $bdf > /sys/bus/pci/drivers/nvidia/unbind'" \
        || { echo "   TIMEOUT unbind 阻塞，卡可能已进入半移除态，建议维护窗口重启节点"; FAIL=1; continue; }
    else
      run "echo vfio-pci > $d/driver_override" || { echo "   FAIL 写 driver_override 失败"; FAIL=1; continue; }
    fi
    run "echo $bdf > /sys/bus/pci/drivers_probe" || { echo "   FAIL 写 drivers_probe 失败"; FAIL=1; continue; }
    pause 1
  fi

  grp="$(basename "$(readlink "$d/iommu_group" 2>/dev/null)" 2>/dev/null || echo '')"
  # group 内若有上游桥绑在 pcieport 上，解绑它，让 group 变成 viable
  if [ -n "$grp" ]; then
    for m in /sys/kernel/iommu_groups/"$grp"/devices/*; do
      mb="$(basename "$m")"
      [ "$mb" = "$bdf" ] && continue
      md="$(basename "$(readlink "/sys/bus/pci/devices/$mb/driver" 2>/dev/null)" 2>/dev/null || echo '')"
      if [ "$md" = "pcieport" ]; then
        echo "   group $grp 含上游桥 $mb(pcieport)，解绑使 group 可用"
        run "echo vfio-pci > /sys/bus/pci/devices/$mb/driver_override" \
          || { echo "   FAIL 写桥 $mb driver_override 失败"; FAIL=1; }
        run "timeout 20 bash -c 'echo $mb > /sys/bus/pci/drivers/pcieport/unbind'" \
          || echo "   WARN 解绑桥 $mb 失败或超时"
      elif [ -n "$md" ] && [ "$md" != "vfio-pci" ] && [ "$md" != "pci-stub" ]; then
        echo "   WARN group $grp 内 $mb 绑在 $md 上，需要一起处理"
        FAIL=1
      fi
    done
  fi

  drv="$(basename "$(readlink "$d/driver" 2>/dev/null)" 2>/dev/null || echo '')"
  grp="$(basename "$(readlink "$d/iommu_group" 2>/dev/null)" 2>/dev/null || echo '')"
  if [ "$drv" = "vfio-pci" ] && [ -c "/dev/vfio/$grp" ]; then
    echo "   OK driver=vfio-pci group=$grp /dev/vfio/$grp 就绪"
  elif [ "$APPLY" = "1" ]; then
    echo "   FAIL 恢复后仍不可用 driver=${drv:-none} group=${grp:-none}"
    FAIL=1
  else
    echo "   BAD driver=${drv:-none} group=${grp:-none}（只读诊断，未执行恢复）"
    FAIL=1
  fi
done

echo "--- /dev/vfio ---"
ls /dev/vfio/ 2>/dev/null || echo "(no /dev/vfio directory)"
if [ "$APPLY" != "1" ]; then
  echo "--- 只读诊断结束，未做任何写操作；要执行恢复：--apply（交互二次确认）或 --apply --yes ---"
fi
exit "$FAIL"
