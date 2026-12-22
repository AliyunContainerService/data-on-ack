#!/usr/bin/env python3
"""winvm-e2b.py — E2B 认领 + envd 数据面驱动 Windows GPU 沙箱（零第三方依赖）。

链路：
  claim  → POST {MANAGER}/sandboxes            （E2B 控制面：从 SandboxSet 池认领一个沙箱）
  exec   → POST {GATEWAY}/process.Process/Start（envd Connect 流式：在沙箱容器里执行命令）
  guest  → 容器内 curl http://127.0.0.1:15000/?cmd=<Windows 命令>（QEMU hostfwd 到 guest 命令服务）
  shot   → 容器内 QMP screendump（真实桌面截图）
  get/put→ envd /files 读写 guest 文件（经容器中转）

环境变量：
  E2B_MANAGER   默认 http://127.0.0.1:18788   （kubectl port-forward svc/sandbox-manager 18788:8080）
  E2B_GATEWAY   默认 http://127.0.0.1:18789   （kubectl port-forward svc/sandbox-gateway 18789:7788）
  E2B_API_KEY   团队 API Key（必填，claim 用）
  E2B_SANDBOX_ID / E2B_ENVD_TOKEN  认领结果，exec/guest/shot/get/put 用
  E2B_DOMAIN    默认 winvm.test（用 Host 路由时需要；本脚本默认用 e2b-sandbox-id 头，无需 DNS）
  WINVM_EXEC_PORT 默认 15000（与 launch-winvm.sh 的 EXEC_PORT 一致）

例：
  export E2B_API_KEY=$(cat ~/.secrets/e2b-team-key.txt)
  python3 winvm-e2b.py claim --template winvm --timeout 3600
  export E2B_SANDBOX_ID=... E2B_ENVD_TOKEN=...
  python3 winvm-e2b.py exec -- hostname
  python3 winvm-e2b.py guest -- "nvidia-smi"
  python3 winvm-e2b.py shot --name desktop
"""
import argparse
import base64
import http.client
import json
import os
import shlex
import sys
import urllib.parse
import urllib.request

MANAGER = os.environ.get("E2B_MANAGER", "http://127.0.0.1:18788")
GATEWAY = os.environ.get("E2B_GATEWAY", "http://127.0.0.1:18789")
DOMAIN = os.environ.get("E2B_DOMAIN", "winvm.test")
EXEC_PORT = os.environ.get("WINVM_EXEC_PORT", "15000")


def envelope(payload: bytes, flags: int = 0) -> bytes:
    return bytes([flags]) + len(payload).to_bytes(4, "big") + payload


def parse_envelopes(data: bytes):
    i = 0
    while i + 5 <= len(data):
        flags = data[i]
        ln = int.from_bytes(data[i + 1:i + 5], "big")
        yield flags, data[i + 5:i + 5 + ln]
        i += 5 + ln


def http_json(url, method="GET", body=None, headers=None, timeout=120):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Content-Type", "application/json")
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        raw = r.read()
        return r.status, (json.loads(raw) if raw else None)


def envd_headers(sid, token, user="root", extra=None):
    h = {
        "e2b-sandbox-id": sid,
        "e2b-sandbox-port": "49983",
        "X-Access-Token": token,
        "Authorization": "Basic " + base64.b64encode(("%s:" % user).encode()).decode(),
        "Host": "49983-%s.%s" % (sid, DOMAIN),
    }
    h.update(extra or {})
    return h


def envd_start(sid, token, cmd, timeout_ms=600000, user="root", cwd=None):
    """envd process.Process/Start（Connect streaming）。返回 (exit_code, stdout, stderr)。"""
    proc = {"cmd": "/bin/bash", "args": ["-lc", cmd], "envs": {}}
    if cwd:
        proc["cwd"] = cwd
    body = envelope(json.dumps({"process": proc}).encode())
    u = urllib.parse.urlparse(GATEWAY)
    conn = http.client.HTTPConnection(u.hostname, u.port, timeout=timeout_ms / 1000 + 30)
    headers = envd_headers(sid, token, user, {
        "Content-Type": "application/connect+json",
        "Connect-Protocol-Version": "1",
    })
    conn.request("POST", "/process.Process/Start", body=body, headers=headers)
    resp = conn.getresponse()
    raw = resp.read()
    conn.close()
    if resp.status != 200:
        raise RuntimeError("envd Start HTTP %s: %s" % (resp.status, raw[:800].decode("utf-8", "replace")))
    out, err, code = b"", b"", None
    for flags, msg in parse_envelopes(raw):
        try:
            j = json.loads(msg)
        except json.JSONDecodeError:
            continue
        if flags == 2:
            if j.get("error"):
                raise RuntimeError("envd error: %s" % j["error"])
            continue
        ev = j.get("event", {})
        if "data" in ev:
            d = ev["data"]
            if "stdout" in d:
                out += base64.b64decode(d["stdout"])
            if "stderr" in d:
                err += base64.b64decode(d["stderr"])
        elif "end" in ev:
            # Connect JSON 省略零值：exitCode 缺省即 0
            code = ev["end"].get("exitCode", 0)
    return code, out.decode("utf-8", "replace"), err.decode("utf-8", "replace")


def envd_files_get(sid, token, path, user="root"):
    u = urllib.parse.urlparse(GATEWAY)
    conn = http.client.HTTPConnection(u.hostname, u.port, timeout=300)
    conn.request("GET", "/files?path=%s&username=%s" % (urllib.parse.quote(path), urllib.parse.quote(user)),
                 headers=envd_headers(sid, token, user))
    r = conn.getresponse()
    data = r.read()
    conn.close()
    if r.status != 200:
        raise RuntimeError("files GET HTTP %s: %s" % (r.status, data[:400]))
    return data


def envd_files_put(sid, token, path, data, user="root"):
    u = urllib.parse.urlparse(GATEWAY)
    conn = http.client.HTTPConnection(u.hostname, u.port, timeout=600)
    boundary = "----winvmboundary7d9f1c2e"
    name = path.replace("\\", "/").rsplit("/", 1)[-1]
    parts = []
    parts.append(("--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"%s\"\r\n"
                  "Content-Type: application/octet-stream\r\n\r\n" % (boundary, name)).encode())
    parts.append(data)
    parts.append(("\r\n--%s--\r\n" % boundary).encode())
    body = b"".join(parts)
    h = envd_headers(sid, token, user,
                     {"Content-Type": "multipart/form-data; boundary=" + boundary})
    conn.request("POST", "/files?path=%s&username=%s" % (urllib.parse.quote(path), urllib.parse.quote(user)),
                 body=body, headers=h)
    r = conn.getresponse()
    body = r.read()
    conn.close()
    if r.status not in (200, 201, 204):
        raise RuntimeError("files POST HTTP %s: %s" % (r.status, body[:400]))
    return body


def guest_cmd(sid, token, wcmd, exec_port=None, timeout_ms=600000):
    """在容器里 curl guest 命令服务，等价于在 Windows 里执行 wcmd。"""
    port = exec_port or EXEC_PORT
    q = urllib.parse.quote(wcmd, safe="")
    return envd_start(sid, token,
                      "curl -s -m %d 'http://127.0.0.1:%s/?cmd=%s'" % (timeout_ms // 1000, port, q),
                      timeout_ms=timeout_ms)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("action", choices=["claim", "list", "exec", "guest", "shot", "qmp", "get", "put", "delete", "timeout"])
    p.add_argument("--template", default="winvm")
    p.add_argument("--timeout", type=int, default=3600)
    p.add_argument("--id", default=os.environ.get("E2B_SANDBOX_ID"))
    p.add_argument("--token", default=os.environ.get("E2B_ENVD_TOKEN"))
    p.add_argument("--user", default="root")
    p.add_argument("--name", default="shot")
    p.add_argument("--path")
    p.add_argument("--out")
    p.add_argument("--local")
    p.add_argument("--exec-port", default=EXEC_PORT)
    p.add_argument("rest", nargs="*")
    a = p.parse_args()
    key = os.environ.get("E2B_API_KEY", "")

    if a.action == "claim":
        st, js = http_json(MANAGER + "/sandboxes", "POST",
                           {"templateID": a.template, "timeout": a.timeout},
                           {"X-API-Key": key})
        print("HTTP", st)
        print(json.dumps(js, ensure_ascii=False, indent=2))
        return
    if a.action == "list":
        st, js = http_json(MANAGER + "/sandboxes", "GET", None, {"X-API-Key": key})
        print("HTTP", st)
        print(json.dumps(js, ensure_ascii=False, indent=2)[:4000])
        return
    if a.action == "delete":
        req = urllib.request.Request(MANAGER + "/sandboxes/" + a.id, method="DELETE")
        req.add_header("X-API-Key", key)
        with urllib.request.urlopen(req, timeout=60) as r:
            print("HTTP", r.status, r.read()[:200])
        return
    if a.action == "timeout":
        st, js = http_json(MANAGER + "/sandboxes/%s/timeout" % a.id, "POST",
                           {"timeout": a.timeout}, {"X-API-Key": key})
        print("HTTP", st, js)
        return

    if not a.id or not a.token:
        p.error("需要 --id/--token 或 E2B_SANDBOX_ID/E2B_ENVD_TOKEN")

    if a.action == "exec":
        cmd = a.rest[0] if len(a.rest) == 1 else " ".join(shlex.quote(x) for x in a.rest)
        code, out, err = envd_start(a.id, a.token, cmd, user=a.user)
        print("exit:", code)
        print(out, end="")
        if err.strip():
            print("--- stderr ---\n" + err[:2000], file=sys.stderr)
    elif a.action == "guest":
        code, out, err = guest_cmd(a.id, a.token, " ".join(a.rest), a.exec_port)
        print("container_exit:", code)
        print(out)
        if err.strip():
            print("--- stderr ---\n" + err[:1000], file=sys.stderr)
    elif a.action == "shot":
        vm = os.environ.get("VM_NAME", "")
        pre = ('VM_NAME="%s" ' % vm) if vm else 'VM_NAME="$(hostname)" '
        code, out, err = envd_start(
            a.id, a.token,
            "%spython3 /opt/winvm/winvm-qmp.py shot %s" % (pre, a.name), user=a.user)
        print("exit:", code, out.strip(), err[:400])
    elif a.action == "qmp":
        vm = os.environ.get("VM_NAME", "")
        pre = ('VM_NAME="%s" ' % vm) if vm else 'VM_NAME="$(hostname)" '
        code, out, err = envd_start(
            a.id, a.token,
            "%spython3 /opt/winvm/winvm-qmp.py %s" % (pre, " ".join(shlex.quote(x) for x in a.rest)),
            user=a.user)
        print("exit:", code, out.strip(), err[:400])
    elif a.action == "get":
        data = envd_files_get(a.id, a.token, a.path, a.user)
        if a.out:
            with open(a.out, "wb") as f:
                f.write(data)
            print("saved", a.out, len(data), "bytes")
        else:
            sys.stdout.write(data.decode("utf-8", "replace"))
    elif a.action == "put":
        with open(a.local, "rb") as f:
            data = f.read()
        print(envd_files_put(a.id, a.token, a.path, data, a.user)[:400])


if __name__ == "__main__":
    main()
