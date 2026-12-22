#!/usr/bin/env bash
# winvm-mkpod.sh — 按参数生成 Windows GPU 虚拟机 Pod YAML（配合 launch-winvm.sh）
#
# 只读脚本：只把 YAML 打印到 stdout，不连集群、不写文件、不改宿主；--help 同样不做任何写操作。
#
# 用法：
#   bash winvm-mkpod.sh --name winvm-a --gpus 1 --index 0 --node <NODE_NAME> --image <IMAGE> > winvm-a.yaml
#   bash winvm-mkpod.sh --name winvm-2gpu --gpus 2 --node <NODE_NAME> --image <IMAGE> > winvm-2gpu.yaml
#   bash winvm-mkpod.sh --name winvm-nogpu --gpus 0 --disk blank --node <NODE_NAME> --image <IMAGE> > winvm-nogpu.yaml
#
# 参数：
#   --name      Pod 名（同时作为 VM 名）              必填
#   --gpus      直通 GPU 张数 0/1/2/...                默认 1
#   --index     实例序号（错开端口/MAC）               默认 0
#   --vcpus     vCPU                                  默认 16
#   --mem       内存 GiB                              默认 32
#   --disk      clone=从快照克隆(随 Pod 生死) | pvc=用已有 PVC | blank=空盘   默认 clone
#   --snapshot  克隆源 VolumeSnapshot 名               默认 winvm-sys-snap
#   --pvc       --disk pvc 时的 PVC 名                 默认 winvm-sys
#   --size      云盘大小                              默认 128Gi
#   --sc        StorageClass                          默认 alicloud-disk-topology-alltype
#   --node      节点 hostname（kubectl get nodes 查）  必填，也可用环境变量 NODE_NAME
#   --ns        命名空间                              默认 gpu-win-test，也可用环境变量 NS
#   --image     VM 容器镜像（含 QEMU/OVMF/python3/curl）必填，也可用环境变量 WINVM_IMAGE
#   --pull-secret  私有仓库 imagePullSecret 名         可选，也可用环境变量 PULL_SECRET；公开镜像不需要
#   --work-dir  宿主工作目录（hostPath，放 OVMF_VARS 与每 VM 目录）默认 /var/lib/winvm，也可用 WORK_DIR
#   --grace     terminationGracePeriodSeconds          默认取启动脚本的 SHUTDOWN_WAIT+升级余量（90+30=120）
#   --resource  直通资源名                            默认 vfio-dp/gpu
#
# 宽限期单一来源：同目录 launch-winvm.sh（或 launch-winvm.sh）的 --print-grace。
# 设了 SHUTDOWN_WAIT / SHUTDOWN_MARGIN 环境变量，生成的 terminationGracePeriodSeconds 会自动跟随。
set -euo pipefail

NAME=""; GPUS=1; INDEX=0; VCPUS=16; MEM=32; DISK=clone
SNAP=winvm-sys-snap; PVC=winvm-sys; SIZE=128Gi
SC=alicloud-disk-topology-alltype
NODE="${NODE_NAME:-}"; NSN="${NS:-gpu-win-test}"
IMAGE="${WINVM_IMAGE:-}"
PULL_SECRET="${PULL_SECRET:-}"
WORK_DIR="${WORK_DIR:-/var/lib/winvm}"
GRACE_OVERRIDE=""
RES=vfio-dp/gpu

# 取值型选项统一校验：缺值/空值/值写成另一个选项时立刻退出 2（而不是靠 set -u 抛 unbound variable）。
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
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    --name) need_val "$1" $# "${2:-}"; NAME="$2"; shift 2 ;;
    --gpus) need_val "$1" $# "${2:-}"; GPUS="$2"; shift 2 ;;
    --index) need_val "$1" $# "${2:-}"; INDEX="$2"; shift 2 ;;
    --vcpus) need_val "$1" $# "${2:-}"; VCPUS="$2"; shift 2 ;;
    --mem) need_val "$1" $# "${2:-}"; MEM="$2"; shift 2 ;;
    --disk) need_val "$1" $# "${2:-}"; DISK="$2"; shift 2 ;;
    --snapshot) need_val "$1" $# "${2:-}"; SNAP="$2"; shift 2 ;;
    --pvc) need_val "$1" $# "${2:-}"; PVC="$2"; shift 2 ;;
    --size) need_val "$1" $# "${2:-}"; SIZE="$2"; shift 2 ;;
    --sc) need_val "$1" $# "${2:-}"; SC="$2"; shift 2 ;;
    --node) need_val "$1" $# "${2:-}"; NODE="$2"; shift 2 ;;
    --ns) need_val "$1" $# "${2:-}"; NSN="$2"; shift 2 ;;
    --image) need_val "$1" $# "${2:-}"; IMAGE="$2"; shift 2 ;;
    --pull-secret) need_val "$1" $# "${2:-}"; PULL_SECRET="$2"; shift 2 ;;
    --work-dir) need_val "$1" $# "${2:-}"; WORK_DIR="$2"; shift 2 ;;
    --grace) need_val "$1" $# "${2:-}"; GRACE_OVERRIDE="$2"; shift 2 ;;
    --resource) need_val "$1" $# "${2:-}"; RES="$2"; shift 2 ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done
[ -n "$NAME" ] || { echo "--name 必填" >&2; exit 2; }
[ -n "$NODE" ] || { echo "--node 必填（或设 NODE_NAME）：目标节点 hostname，用 kubectl get nodes 查" >&2; exit 2; }
[ -n "$IMAGE" ] || { echo "--image 必填（或设 WINVM_IMAGE）：VM 容器镜像，需含 QEMU/OVMF/python3/curl" >&2; exit 2; }

# ---------- 宽限期：向启动脚本要常量，避免两处各写一个数 ----------
HERE="$(cd "$(dirname "$0")" && pwd)"
LAUNCH_SH="${WINVM_LAUNCH_SH:-}"
if [ -z "$LAUNCH_SH" ]; then
  for c in "$HERE/launch-winvm.sh" "$HERE/launch-winvm.sh"; do
    if [ -f "$c" ]; then LAUNCH_SH="$c"; break; fi
  done
fi
SHUTDOWN_WAIT_VALUE=90
GRACE=120
LAUNCH_BASE="launch-winvm.sh"
if [ -n "$LAUNCH_SH" ] && [ -f "$LAUNCH_SH" ]; then
  LAUNCH_BASE="$(basename "$LAUNCH_SH")"
  if grace_out="$(bash "$LAUNCH_SH" --print-grace)"; then
    while IFS='=' read -r k v; do
      case "$k" in
        SHUTDOWN_WAIT) SHUTDOWN_WAIT_VALUE="$v" ;;
        TERMINATION_GRACE) GRACE="$v" ;;
      esac
    done <<< "$grace_out"
  else
    echo "WARN $LAUNCH_SH --print-grace 执行失败，宽限期回落 90+30=120" >&2
  fi
else
  echo "WARN 同目录找不到 launch-winvm.sh / launch-winvm.sh，宽限期回落 90+30=120" >&2
fi
[ -z "$GRACE_OVERRIDE" ] || GRACE="$GRACE_OVERRIDE"
case "$GRACE" in ''|*[!0-9]*) echo "FATAL: 宽限期必须是正整数（得到 '$GRACE'）" >&2; exit 2 ;; esac
case "$SHUTDOWN_WAIT_VALUE" in ''|*[!0-9]*) echo "FATAL: SHUTDOWN_WAIT 必须是正整数" >&2; exit 2 ;; esac
if [ "$GRACE" -le "$SHUTDOWN_WAIT_VALUE" ]; then
  echo "FATAL: 宽限期 $GRACE 必须大于 SHUTDOWN_WAIT=${SHUTDOWN_WAIT_VALUE}，否则 guest 还没关完就被 SIGKILL" >&2
  exit 2
fi

if [ -n "$PULL_SECRET" ]; then
  PULL_LINE="  imagePullSecrets: [{name: \"$PULL_SECRET\"}]"
else
  PULL_LINE="  # 公开镜像无需 imagePullSecrets；私有仓库用 --pull-secret <PULL_SECRET>"
fi

if [ "$GPUS" -gt 0 ]; then
  RESLINE="      limits: {$RES: $GPUS, cpu: \"$((VCPUS+4))\", memory: $((MEM+16))Gi}
      requests: {$RES: $GPUS, cpu: \"$VCPUS\", memory: $((MEM+8))Gi}"
else
  RESLINE="      limits: {cpu: \"$((VCPUS+4))\", memory: $((MEM+16))Gi}
      requests: {cpu: \"$VCPUS\", memory: $((MEM+8))Gi}"
fi

case "$DISK" in
  clone) VOL="  - name: cloudsys
    ephemeral:
      volumeClaimTemplate:
        spec:
          accessModes: [\"ReadWriteOnce\"]
          volumeMode: Block
          storageClassName: $SC
          resources: {requests: {storage: $SIZE}}
          dataSource: {name: $SNAP, kind: VolumeSnapshot, apiGroup: snapshot.storage.k8s.io}" ;;
  pvc)   VOL="  - {name: cloudsys, persistentVolumeClaim: {claimName: $PVC}}" ;;
  blank) VOL="  - name: cloudsys
    ephemeral:
      volumeClaimTemplate:
        spec:
          accessModes: [\"ReadWriteOnce\"]
          volumeMode: Block
          storageClassName: $SC
          resources: {requests: {storage: $SIZE}}" ;;
  *) echo "--disk 只能是 clone/pvc/blank" >&2; exit 2 ;;
esac

cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $NAME
  namespace: $NSN
  labels: {app: winvm}
spec:
  nodeSelector: {kubernetes.io/hostname: "$NODE"}
  restartPolicy: Never
  # 宽限期 = $LAUNCH_BASE 的 SHUTDOWN_WAIT(${SHUTDOWN_WAIT_VALUE}s) + SIGTERM→SIGKILL 升级余量；
  # 太短会在 guest 关完前强杀 QEMU，显著增加 GPU 掉链风险。改 SHUTDOWN_WAIT 后本值自动跟随。
  terminationGracePeriodSeconds: $GRACE
$PULL_LINE
  containers:
  - name: sandbox
    image: "$IMAGE"
    imagePullPolicy: IfNotPresent
    command: ["/bin/bash", "/opt/winvm/$LAUNCH_BASE"]
    env:
    - {name: VM_NAME, value: "$NAME"}
    - {name: INSTANCE_INDEX, value: "$INDEX"}
    - {name: VCPUS, value: "$VCPUS"}
    - {name: MEM_GIB, value: "$MEM"}
    - {name: DISKS, value: "/dev/cloudsys"}
    - {name: BOOT_TIMING, value: "1"}
    - {name: SHUTDOWN_WAIT, value: "$SHUTDOWN_WAIT_VALUE"}
    securityContext:
      privileged: false
      runAsUser: 0
      capabilities:
        add: ["SYS_ADMIN", "SYS_RAWIO", "NET_ADMIN", "IPC_LOCK", "SYS_RESOURCE"]
    resources:
$RESLINE
    volumeDevices:
    - {name: cloudsys, devicePath: /dev/cloudsys}
    volumeMounts:
    - {mountPath: /opt/winvm, name: launch}
    - {mountPath: /work, name: work}
  volumes:
  - {name: launch, configMap: {name: winvm-launch}}
  - {name: work, hostPath: {path: "$WORK_DIR", type: Directory}}
$VOL
YAML
