#!/usr/bin/env python3
"""winvm-qmp.py — QMP 小工具（截屏 / 键盘 / 状态），支持同节点多 VM。

用法：
  VM_NAME=winvm-a python3 winvm-qmp.py shot desktop      # 截屏到 /work/<VM_NAME>/desktop.ppm
  VM_NAME=winvm-a python3 winvm-qmp.py keys ret
  VM_NAME=winvm-a python3 winvm-qmp.py type "notepad"
  VM_NAME=winvm-a python3 winvm-qmp.py run "cmd /c nvidia-smi"
  VM_NAME=winvm-a python3 winvm-qmp.py status

socket 路径：QMP_SOCK 环境变量优先，否则 /run/<VM_NAME>/qmp.sock（与 launch-winvm.sh 一致）。
截图输出目录：SHOT_DIR 环境变量优先，否则 /work/<VM_NAME>。
"""
import json
import os
import socket
import sys
import time

VM = os.environ.get("VM_NAME", "winvm")
SOCK = os.environ.get("QMP_SOCK", "/run/%s/qmp.sock" % VM)
SHOT_DIR = os.environ.get("SHOT_DIR", "/work/%s" % VM)

s = socket.socket(socket.AF_UNIX)
s.settimeout(60)
s.connect(SOCK)
f = s.makefile("rw")
f.readline()
s.sendall(b'{"execute":"qmp_capabilities"}\n')
f.readline()


def cmd(c):
    s.sendall(json.dumps(c).encode() + b"\n")
    r = f.readline()
    if '"error"' in r:
        print("QMPERR", r.strip())
    return r


def keys(*ks, hold=100):
    return cmd({"execute": "send-key",
                "arguments": {"keys": [{"type": "qcode", "data": k} for k in ks], "hold-time": hold}})


def shot(name):
    os.makedirs(SHOT_DIR, exist_ok=True)
    path = os.path.join(SHOT_DIR, "%s.ppm" % name)
    cmd({"execute": "screendump", "arguments": {"filename": path}})
    return path


SHIFT = {":": "semicolon", '"': "apostrophe", "<": "comma", ">": "dot", "?": "slash", "_": "minus",
         "+": "equal", "~": "grave", "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6",
         "&": "7", "*": "8", "(": "9", ")": "0", "{": "bracket_left", "}": "bracket_right",
         "|": "backslash"}
PLAIN = {"\\": "backslash", ".": "dot", "-": "minus", "/": "slash", ";": "semicolon", ",": "comma",
         "[": "bracket_left", "]": "bracket_right", "'": "apostrophe", "`": "grave", "=": "equal"}


def ev(k, down):
    return cmd({"execute": "input-send-event",
                "arguments": {"events": [{"type": "key", "data": {"down": down, "key": {"type": "qcode", "data": k}}}]}})


def tap(k, delay=0.15):
    ev(k, True)
    time.sleep(0.08)
    ev(k, False)
    time.sleep(delay)


def shifted(base, delay=0.15):
    ev("shift", True)
    time.sleep(0.1)
    ev(base, True)
    time.sleep(0.08)
    ev(base, False)
    time.sleep(0.05)
    ev("shift", False)
    time.sleep(delay)


def typestr(t, delay=0.15):
    for ch in t:
        if ch.isupper():
            shifted(ch.lower(), delay)
        elif ch in SHIFT:
            shifted(SHIFT[ch], delay)
        elif ch.islower() or ch.isdigit():
            tap(ch, delay)
        elif ch == " ":
            tap("spc", delay)
        elif ch in PLAIN:
            tap(PLAIN[ch], delay)
        else:
            print("SKIP", repr(ch))


# ---- 鼠标（绝对坐标，屏幕分辨率由 SHOT_W/SHOT_H 指定，默认 1280x800）----
W = int(os.environ.get("SHOT_W", "1280"))
H = int(os.environ.get("SHOT_H", "800"))


def abspos(x, y):
    cmd({"execute": "input-send-event", "arguments": {"events": [
        {"type": "abs", "data": {"axis": "x", "value": int(x / W * 32767)}},
        {"type": "abs", "data": {"axis": "y", "value": int(y / H * 32767)}}]}})


def btn(b, down):
    cmd({"execute": "input-send-event",
         "arguments": {"events": [{"type": "btn", "data": {"down": down, "button": b}}]}})


def click(x, y, b="left"):
    abspos(x, y)
    time.sleep(0.2)
    btn(b, True)
    time.sleep(0.1)
    btn(b, False)
    time.sleep(0.3)


def drag(x1, y1, x2, y2, b="middle", steps=20):
    abspos(x1, y1)
    time.sleep(0.2)
    btn(b, True)
    time.sleep(0.2)
    for i in range(1, steps + 1):
        abspos(x1 + (x2 - x1) * i / steps, y1 + (y2 - y1) * i / steps)
        time.sleep(0.05)
    time.sleep(0.2)
    btn(b, False)
    time.sleep(0.3)


def main():
    op = sys.argv[1]
    if op == "status":
        print(cmd({"execute": "query-status"}))
    elif op == "shot":
        p = shot(sys.argv[2])
        time.sleep(1.5)
        print("shot", p)
    elif op == "keys":
        ks = sys.argv[2:]
        hold = 100
        if ks and ks[0].startswith("hold="):
            hold = int(ks[0][5:])
            ks = ks[1:]
        print(keys(*ks, hold=hold))
    elif op == "type":
        for t in sys.argv[2:]:
            typestr(t)
            time.sleep(0.4)
        print("typed", sys.argv[2:])
    elif op == "enter":
        keys("ret")
        time.sleep(float(sys.argv[2]) if len(sys.argv) > 2 else 3)
        print("enter")
    elif op == "run":
        for i, t in enumerate(sys.argv[2:]):
            keys("meta_l", "r")
            time.sleep(2)
            keys("ctrl", "a")
            time.sleep(0.4)
            typestr(t)
            time.sleep(0.5)
            keys("ret")
            time.sleep(3)
            shot("run-after%d" % i)
        print("run done")
    elif op == "raw":
        print(cmd(json.loads(sys.argv[2])))
    elif op == "click":
        click(float(sys.argv[2]), float(sys.argv[3]), sys.argv[4] if len(sys.argv) > 4 else "left")
        print("click done")
    elif op == "move":
        abspos(float(sys.argv[2]), float(sys.argv[3]))
        print("move done")
    elif op == "drag":
        drag(float(sys.argv[2]), float(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5]),
             sys.argv[6] if len(sys.argv) > 6 else "middle")
        print("drag done")
    else:
        print(__doc__)


if __name__ == "__main__":
    main()
