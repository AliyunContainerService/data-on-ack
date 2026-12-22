#!/usr/bin/env bash
# 多轮起停 soak：验证「优雅关机 + disable_idle_d3=1」下 GPU 是否还会掉链。
#
# 用法：
#   NODE_NAME=<NODE_NAME> WINVM_IMAGE=<IMAGE> DEBUG_POD=<DEBUG_POD> \
#     bash winvm-soak.sh <轮数> [每轮卡数序列，默认 "1 2 1 2 1"]
#
# 环境变量：
#   NODE_NAME    必填，目标节点 hostname（kubectl get nodes 查）
#   WINVM_IMAGE  必填，VM 容器镜像（含 QEMU/OVMF/python3/curl）
#   DEBUG_POD    必填，能 chroot /host 的节点调试 Pod 名（创建方式见下）
#   NS           命名空间，默认 gpu-win-test
#   PULL_SECRET  可选，私有仓库 imagePullSecret 名
#   WORK_DIR     可选，宿主工作目录（hostPath），默认 /var/lib/winvm
#   OUT          结果文件，默认 soak-results.txt
#
# 调试 Pod 怎么来（示例：挂宿主根到 /host 的特权 Pod，仅供运维排查，用完即删）：
#   kubectl -n <NAMESPACE> apply -f - <<'YAML'
#   apiVersion: v1
#   kind: Pod
#   metadata: {name: <DEBUG_POD>, namespace: <NAMESPACE>}
#   spec:
#     nodeName: <NODE_NAME>
#     hostPID: true
#     restartPolicy: Never
#     containers:
#     - name: debug
#       image: <BUSYBOX_IMAGE>
#       command: ["sleep", "infinity"]
#       securityContext: {privileged: true}
#       volumeMounts: [{name: host, mountPath: /host}]
#     volumes: [{name: host, hostPath: {path: /}}]
#   YAML
#
# 写操作分区：本脚本**不是只读脚本**——会创建/删除测试 Pod（云盘随 Pod 回收）并写结果文件 ${OUT}。
#   卡健康后检固定用 `--post-test --no-recover`（只判不修），不会 unbind、写寄存器或重枚举任何卡。
#   `--help` 只打印本说明，不做任何写操作。
# 需要：kubectl 可用、winvm-mkpod.sh 同目录、节点上已装 winvm-preflight.sh / gpu-recover.sh。
# 本脚本刻意不使用 set -e：soak 要跑完所有轮次再汇总；关键 kubectl 写操作都显式检查返回值。
set -uo pipefail
case "${1:-}" in
  -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
  -*) echo "unknown option: $1（本脚本只接受位置参数：<轮数> [卡数序列]，见 --help）" >&2; exit 2 ;;
esac
HERE="$(cd "$(dirname "$0")" && pwd)"
NS="${NS:-gpu-win-test}"
DEBUG_POD="${DEBUG_POD:-}"
NODE_NAME="${NODE_NAME:-}"
WINVM_IMAGE="${WINVM_IMAGE:-}"
WORK_DIR="${WORK_DIR:-/var/lib/winvm}"
[ -n "$DEBUG_POD" ] || { echo "必须设置 DEBUG_POD=<能 chroot /host 的节点调试 Pod 名>（创建方式见 --help）" >&2; exit 2; }
[ -n "$NODE_NAME" ] || { echo "必须设置 NODE_NAME=<目标节点 hostname>（kubectl get nodes 查）" >&2; exit 2; }
[ -n "$WINVM_IMAGE" ] || { echo "必须设置 WINVM_IMAGE=<VM 容器镜像>" >&2; exit 2; }
ROUNDS="${1:-5}"
SEQ="${2:-1 2 1 2 1}"
case "$ROUNDS" in ''|*[!0-9]*) echo "轮数必须是正整数，得到：$ROUNDS" >&2; exit 2 ;; esac
if [ "$ROUNDS" -lt 1 ]; then echo "轮数必须 ≥1，得到：$ROUNDS" >&2; exit 2; fi
for g in $SEQ; do
  case "$g" in ''|*[!0-9]*) echo "卡数序列只能是非负整数，得到：$g" >&2; exit 2 ;; esac
done
OUT="${OUT:-soak-results.txt}"
FAIL=0

MKPOD_EXTRA=(--work-dir "$WORK_DIR")
[ -z "${PULL_SECRET:-}" ] || MKPOD_EXTRA+=(--pull-secret "$PULL_SECRET")

hostcmd() { kubectl -n "$NS" exec "$DEBUG_POD" -- chroot /host bash -c "$1" 2>&1; }

TMPD="$(mktemp -d)" || { echo "无法创建临时目录" >&2; exit 2; }
trap 'rm -rf "$TMPD"' EXIT

: > "$OUT" || { echo "无法写结果文件 $OUT" >&2; exit 2; }
echo "=== soak 开始 $(date -u +%FT%TZ) ===" | tee -a "$OUT"
hostcmd 'cat /sys/module/vfio_pci/parameters/disable_idle_d3' | tee -a "$OUT"
LINKDOWN_BEFORE=$(hostcmd 'dmesg | grep -c "Link Down"' | tail -1)
echo "起始 Link Down 计数=$LINKDOWN_BEFORE" | tee -a "$OUT"

i=0
for g in $SEQ; do
  i=$((i+1))
  if [ "$i" -gt "$ROUNDS" ]; then break; fi
  name="winvm-soak-$i"
  echo "" | tee -a "$OUT"
  echo "--- 第 $i 轮：${g} 卡 ---" | tee -a "$OUT"
  if ! bash "$HERE/winvm-mkpod.sh" --name "$name" --gpus "$g" --index 0 \
        --node "$NODE_NAME" --image "$WINVM_IMAGE" "${MKPOD_EXTRA[@]}" > "$TMPD/$name.yaml"; then
    echo "FAIL 生成 Pod YAML 失败，终止 soak" | tee -a "$OUT"; FAIL=1; break
  fi
  if ! kubectl apply -f "$TMPD/$name.yaml" >> "$OUT" 2>&1; then
    echo "FAIL 第 $i 轮 kubectl apply 失败，跳过本轮" | tee -a "$OUT"; FAIL=1; continue
  fi
  for _ in $(seq 1 300); do
    if grep -q T1 <<< "$(kubectl -n "$NS" exec "$name" -- cat "/work/$name/boot-timing.log" 2>/dev/null)"; then break; fi
    sleep 2
  done
  kubectl -n "$NS" exec "$name" -- cat "/work/$name/boot-timing.log" 2>/dev/null | tee -a "$OUT"
  echo "删除 Pod（优雅关机）..." | tee -a "$OUT"
  TD=$(date +%s)
  if ! kubectl -n "$NS" delete pod "$name" --wait=true --timeout=180s >> "$OUT" 2>&1; then
    echo "WARN 第 $i 轮删除 Pod 返回非 0（可能超时），继续后检" | tee -a "$OUT"; FAIL=1
  fi
  echo "删除耗时 $(( $(date +%s) - TD ))s" | tee -a "$OUT"
  sleep 5
  echo "后检（只判不修）：" | tee -a "$OUT"
  hostcmd 'bash /usr/local/bin/winvm-preflight.sh --post-test --no-recover' | tail -12 | tee -a "$OUT"
  LD=$(hostcmd 'dmesg | grep -c "Link Down"' | tail -1)
  echo "本轮结束 Link Down 计数=$LD" | tee -a "$OUT"
done

echo "" | tee -a "$OUT"
LINKDOWN_AFTER=$(hostcmd 'dmesg | grep -c "Link Down"' | tail -1)
echo "=== soak 结束 $(date -u +%FT%TZ) ===" | tee -a "$OUT"
echo "Link Down 计数：起始 $LINKDOWN_BEFORE → 结束 ${LINKDOWN_AFTER}（新增 $((LINKDOWN_AFTER-LINKDOWN_BEFORE))）" | tee -a "$OUT"
if [ "$FAIL" != "0" ]; then echo "本次 soak 有失败步骤，详见 $OUT" | tee -a "$OUT"; fi
exit "$FAIL"
