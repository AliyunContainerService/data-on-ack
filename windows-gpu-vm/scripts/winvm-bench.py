#!/usr/bin/env python3
"""winvm-bench.py — 用 E2B 认领 + envd 数据面驱动 Windows GPU 基准（Unigine Heaven Basic，官方免费）。

全程只走 envd：
  process.Process/Start  → 在沙箱容器里下发命令（容器再经 QEMU hostfwd 调 guest 命令服务 / QMP）
  /files                 → 写采样脚本、取回 GPU 采样 CSV 与截图
不使用 kubectl exec 替代 envd。

前置：
  export E2B_SANDBOX_ID=... E2B_ENVD_TOKEN=...   （winvm-e2b.py claim 的输出）
  export E2B_GATEWAY=http://127.0.0.1:18789      （kubectl port-forward svc/sandbox-gateway）

用法：
  python3 winvm-bench.py --out-dir evidence --tag 1gpu
  python3 winvm-bench.py --out-dir evidence --tag 2gpu --launcher-click 884 211
"""
import argparse
import importlib.util
import json
import os
import time
import urllib.parse

_HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("winvm_e2b", os.path.join(_HERE, "winvm-e2b.py"))
we = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(we)

SAMPLER = r"""#!/bin/bash
# 在沙箱容器内运行：每 3 秒经 QEMU hostfwd 采一次 guest GPU 指标
OUT="$1"; PORT="${2:-15000}"; N="${3:-120}"
Q='%s'
for i in $(seq 1 "$N"); do
  TS=$(date -u +%%FT%%TZ)
  R=$(curl -s -m 5 "http://127.0.0.1:$PORT/?cmd=$Q" | tr -d '\r' | grep -E '^[0-9]+, *[0-9]+,')
  while IFS= read -r line; do
    [ -n "$line" ] && echo "$TS,$line" >> "$OUT"
  done <<< "$R"
  sleep 3
done
"""

GPU_QUERY = "nvidia-smi --query-gpu=index,utilization.gpu,memory.used,power.draw --format=csv,noheader,nounits"
# CSV 列：时间, GPU序号, 利用率%, 显存MiB, 功耗W


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--id", default=os.environ.get("E2B_SANDBOX_ID"))
    p.add_argument("--token", default=os.environ.get("E2B_ENVD_TOKEN"))
    p.add_argument("--exec-port", default=os.environ.get("WINVM_EXEC_PORT", "15000"))
    p.add_argument("--out-dir", default=".")
    p.add_argument("--tag", default="bench")
    p.add_argument("--duration", type=int, default=270, help="基准运行观察时长（秒）")
    p.add_argument("--launcher-click", nargs=2, type=float, default=[922, 531],
                   help="Heaven 启动器上 RUN 按钮的屏幕坐标（1280x800 屏幕）")
    p.add_argument("--bench-click", nargs=2, type=float, default=[54, 41],
                   help="Heaven 运行窗口左上角 Benchmark 按钮坐标")
    p.add_argument("--skip-launch", action="store_true")
    p.add_argument("--skip-run", action="store_true", help="Heaven 已在运行，直接点 Benchmark")
    a = p.parse_args()
    sid, tok = a.id, a.token
    assert sid and tok, "需要 E2B_SANDBOX_ID / E2B_ENVD_TOKEN"
    os.makedirs(a.out_dir, exist_ok=True)
    log = []

    def rec(step, detail):
        e = {"t": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "step": step, "detail": detail}
        log.append(e)
        print("[%s] %s: %s" % (e["t"], step, str(detail)[:400]), flush=True)

    def sh(cmd, timeout_ms=180000):
        return we.envd_start(sid, tok, cmd, timeout_ms=timeout_ms)

    def guest(wcmd, timeout_ms=180000):
        return we.guest_cmd(sid, tok, wcmd, a.exec_port, timeout_ms=timeout_ms)

    def qmp(*args):
        return sh('VM_NAME="$(hostname)" python3 /opt/winvm/winvm-qmp.py ' +
                  " ".join("'%s'" % x for x in args))

    # 1. 环境核对
    c, o, e = guest("nvidia-smi -L")
    rec("guest_gpu_list", o.strip())
    c, o, e = sh("hostname; echo ---; cat /work/$(hostname)/boot-timing.log")
    rec("sandbox_and_boot_timing", o.strip())

    # 2. 经 envd /files 写入采样脚本，再经 envd 启动采样
    vm = sh("hostname")[1].strip()
    work = "/work/%s" % vm
    sampler = SAMPLER % urllib.parse.quote(GPU_QUERY, safe="")
    we.envd_files_put(sid, tok, "/tmp/gpu-sample.sh", sampler.encode())
    rec("sampler_uploaded", "/tmp/gpu-sample.sh via envd /files")
    sh("nohup bash /tmp/gpu-sample.sh %s/gpu-util-%s.csv %s 120 > /tmp/sampler.log 2>&1 & echo started"
       % (work, a.tag, a.exec_port))
    rec("sampler_started", "%s/gpu-util-%s.csv" % (work, a.tag))

    # 3. 启动 Heaven（QMP Win+R，保证跑在交互桌面会话）
    if not a.skip_launch and not a.skip_run:
        qmp("run", r"C:\run-heaven.bat")
        rec("heaven_launcher", "QMP Win+R -> C:\\run-heaven.bat")
        time.sleep(14)
        qmp("shot", "launcher-%s" % a.tag)
        rec("shot", "launcher-%s" % a.tag)

    # 4. 点 RUN 进入 Heaven，再点左上角 Benchmark 开始 26 场景基准
    if not a.skip_run:
        qmp("click", str(a.launcher_click[0]), str(a.launcher_click[1]))
        rec("run_clicked", a.launcher_click)
        time.sleep(18)
    qmp("click", str(a.bench_click[0]), str(a.bench_click[1]))
    rec("benchmark_clicked", a.bench_click)

    # 5. 运行期间定时截屏
    marks = [20, 60, 120, 180, 240, a.duration]
    t0 = time.time()
    shots = []
    for m in marks:
        wait = m - (time.time() - t0)
        if wait > 0:
            time.sleep(wait)
        name = "run-%s-%03d" % (a.tag, m)
        qmp("shot", name)
        shots.append(name)
        rec("shot", name)

    # 6. 停采样，取回结果
    sh("pkill -f gpu-sample.sh || true; wc -l %s/gpu-util-%s.csv" % (work, a.tag))
    rec("sampler_stopped", "")
    got = []
    for name in ([] if a.skip_launch or a.skip_run else ["launcher-%s" % a.tag]) + shots:
        try:
            data = we.envd_files_get(sid, tok, "%s/%s.ppm" % (work, name))
            local = os.path.join(a.out_dir, "bench-%s-%s.ppm" % (a.tag, name))
            with open(local, "wb") as f:
                f.write(data)
            got.append(local)
        except Exception as ex:
            rec("fetch_failed", "%s: %s" % (name, ex))
    try:
        data = we.envd_files_get(sid, tok, "%s/gpu-util-%s.csv" % (work, a.tag))
        local = os.path.join(a.out_dir, "bench-gpu-util-%s.csv" % a.tag)
        with open(local, "wb") as f:
            f.write(data)
        got.append(local)
        rec("gpu_samples", "%d bytes" % len(data))
    except Exception as ex:
        rec("fetch_failed", "gpu-util: %s" % ex)

    with open(os.path.join(a.out_dir, "bench-%s.json" % a.tag), "w") as f:
        json.dump({"sandboxID": sid, "vm": vm, "execPort": a.exec_port,
                   "engine": "Unigine Heaven Benchmark 4.0 Basic Edition (Direct3D11)",
                   "log": log, "files": got}, f, ensure_ascii=False, indent=2)
    rec("done", os.path.join(a.out_dir, "bench-%s.json" % a.tag))


if __name__ == "__main__":
    main()
