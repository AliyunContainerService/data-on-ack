#!/usr/bin/env python3
"""winvm-clone-timing.py — 云盘克隆生命周期分段计时 / 回收验证。

create  : 应用 Pod YAML，逐秒采样 PVC/PV/Pod 状态，输出分段耗时（JSON + 表格）
delete  : 删除 Pod，验证 PVC → PV → 云盘是否随之消失（Generic Ephemeral + reclaimPolicy=Delete）

例：
  python3 winvm-clone-timing.py create --yaml manifests/pod-single-gpu.yaml --name winvm-clone-a
  python3 winvm-clone-timing.py delete --name winvm-clone-a
"""
import argparse
import json
import subprocess
import sys
import time
from datetime import datetime, timezone

NS = "gpu-win-test"


def kc(*args, check=True):
    p = subprocess.run(["kubectl", "-n", NS, *args], capture_output=True, text=True)
    if check and p.returncode != 0:
        raise RuntimeError(p.stderr.strip())
    return p.stdout.strip()


def jget(kind, name):
    out = kc("get", kind, name, "-o", "json", check=False)
    if not out:
        return None
    try:
        return json.loads(out)
    except json.JSONDecodeError:
        return None


def now():
    return time.time()


def iso(t):
    return datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_k8s_ts(s):
    if not s:
        return None
    return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()


def log(ev, t, extra=None):
    rec = {"event": ev, "epoch": round(t, 3), "utc": iso(t)}
    if extra:
        rec.update(extra)
    print(json.dumps(rec, ensure_ascii=False), flush=True)
    return rec


def do_create(a):
    events = []
    t_apply = now()
    kc("apply", "-f", a.yaml)
    events.append(log("pod_apply", t_apply))
    pvc_name = "%s-%s" % (a.name, a.volume)
    seen = {}
    deadline = t_apply + a.timeout
    disk_id = None
    while now() < deadline:
        pvc = jget("pvc", pvc_name)
        if pvc and "pvc_created" not in seen:
            seen["pvc_created"] = parse_k8s_ts(pvc["metadata"]["creationTimestamp"]) or now()
            events.append(log("pvc_created", seen["pvc_created"], {"pvc": pvc_name}))
        if pvc and pvc["status"].get("phase") == "Bound" and "pvc_bound" not in seen:
            seen["pvc_bound"] = now()
            disk_id = pvc["spec"].get("volumeName")
            events.append(log("pvc_bound", seen["pvc_bound"], {"pv": disk_id}))
        pod = jget("pod", a.name)
        if pod:
            for c in pod["status"].get("conditions", []):
                if c["type"] == "PodScheduled" and c["status"] == "True" and "pod_scheduled" not in seen:
                    seen["pod_scheduled"] = parse_k8s_ts(c.get("lastTransitionTime")) or now()
                    events.append(log("pod_scheduled", seen["pod_scheduled"]))
            for cs in pod["status"].get("containerStatuses", []):
                st = cs.get("state", {})
                if "running" in st and "container_started" not in seen:
                    seen["container_started"] = parse_k8s_ts(st["running"].get("startedAt")) or now()
                    events.append(log("container_started", seen["container_started"]))
            if pod["status"].get("phase") == "Failed":
                events.append(log("pod_failed", now(), {"reason": pod["status"].get("reason")}))
                break
        if "container_started" in seen:
            tl = kc("exec", a.name, "--", "bash", "-c",
                    "cat /work/*/boot-timing.log 2>/dev/null || true", check=False)
            if "T1 exec_ready_epoch=" in tl:
                for line in tl.splitlines():
                    if line.startswith("T0 qemu_start_epoch="):
                        seen["qemu_start"] = float(line.split("=")[1].split()[0])
                        events.append(log("qemu_start", seen["qemu_start"]))
                    if line.startswith("T1 exec_ready_epoch="):
                        seen["exec_ready"] = float(line.split("=")[1].split()[0])
                        events.append(log("guest_exec_ready", seen["exec_ready"]))
                break
        time.sleep(1)

    print("\n--- 分段耗时 ---", flush=True)

    def delta(x, y, label):
        if x in seen and y in seen:
            print("%-42s %6.1f s" % (label, seen[y] - seen[x]), flush=True)

    delta("pod_apply", "pvc_created", "Pod 创建 → PVC 出现")
    delta("pvc_created", "pvc_bound", "PVC 出现 → Bound（云盘克隆完成）")
    delta("pvc_bound", "container_started", "Bound → 容器启动（attach+mount）")
    delta("qemu_start", "exec_ready", "QEMU 启动 → guest 可执行命令")
    delta("pod_apply", "exec_ready", "端到端：kubectl apply → guest 可执行命令")
    out = {"pod": a.name, "pvc": pvc_name, "disk": disk_id, "events": events,
           "marks": {k: round(v, 3) for k, v in seen.items()}}
    if a.out:
        with open(a.out, "w") as f:
            json.dump(out, f, ensure_ascii=False, indent=2)
        print("written", a.out)
    return out


def do_delete(a):
    pvc_name = "%s-%s" % (a.name, a.volume)
    pvc = jget("pvc", pvc_name)
    pv = pvc["spec"].get("volumeName") if pvc else None
    print(json.dumps({"deleting_pod": a.name, "pvc": pvc_name, "pv": pv}, ensure_ascii=False), flush=True)
    t0 = now()
    kc("delete", "pod", a.name, "--wait=false")
    marks = {"delete_issued": t0}
    deadline = t0 + a.timeout
    while now() < deadline:
        if "pod_gone" not in marks and jget("pod", a.name) is None:
            marks["pod_gone"] = now()
            log("pod_gone", marks["pod_gone"])
        if "pvc_gone" not in marks and jget("pvc", pvc_name) is None:
            marks["pvc_gone"] = now()
            log("pvc_gone", marks["pvc_gone"])
        if pv and "pv_gone" not in marks:
            p = subprocess.run(["kubectl", "get", "pv", pv, "-o", "json"], capture_output=True, text=True)
            if p.returncode != 0:
                marks["pv_gone"] = now()
                log("pv_gone", marks["pv_gone"], {"pv": pv})
        if "pvc_gone" in marks and (not pv or "pv_gone" in marks):
            break
        time.sleep(1)
    print("\n--- 回收耗时 ---", flush=True)
    for k in ("pod_gone", "pvc_gone", "pv_gone"):
        if k in marks:
            print("%-20s %6.1f s" % (k, marks[k] - t0), flush=True)
        else:
            print("%-20s   未完成（超时 %ss）" % (k, a.timeout), flush=True)
    res = {"pod": a.name, "pvc": pvc_name, "pv": pv,
           "marks": {k: round(v, 3) for k, v in marks.items()},
           "reclaimed": "pvc_gone" in marks and (not pv or "pv_gone" in marks)}
    if a.out:
        with open(a.out, "w") as f:
            json.dump(res, f, ensure_ascii=False, indent=2)
        print("written", a.out)
    return res


def main():
    global NS
    p = argparse.ArgumentParser()
    p.add_argument("action", choices=["create", "delete"])
    p.add_argument("--yaml")
    p.add_argument("--name", required=True)
    p.add_argument("--volume", default="cloudsys")
    p.add_argument("--ns", default=NS)
    p.add_argument("--timeout", type=int, default=900)
    p.add_argument("--out")
    a = p.parse_args()
    NS = a.ns
    if a.action == "create":
        if not a.yaml:
            p.error("create 需要 --yaml")
        do_create(a)
    else:
        do_delete(a)


if __name__ == "__main__":
    main()
