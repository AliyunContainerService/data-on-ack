# 虚拟机容器镜像与 guest 命令服务

本目录提供两样东西，补齐「客户自助跑通」的最后两块：

1. `Dockerfile`：虚拟机容器镜像（QEMU + UEFI 固件 + python3 + curl + socat + 启动与 QMP 脚本）。
2. `guest-exec-server.ps1`：Windows 虚拟机内的最小 HTTP 命令服务，监听 5000。

## 为什么需要 guest 命令服务

启动脚本用 QEMU 用户态网络把宿主端口映射到 guest：

| 宿主端口（默认） | guest 端口 | 用途 |
| --- | --- | --- |
| 13389 | 3389 | 远程桌面 |
| 15000 | 5000 | 本命令服务：启动计时、`nvidia-smi` 验证、`winvm-e2b.py guest`、`winvm-bench.py` |
| 15900 | 5900 | VNC（可选） |

没有这个服务，容器侧无法判断虚拟机何时可执行命令，也无法远程下发命令。

## 构建镜像

构建上下文是**组件根目录** `windows-gpu-vm/`（脚本在 `scripts/` 下，不需要先拷贝）：

```bash
cd windows-gpu-vm
docker build -f image/Dockerfile -t <REGISTRY>/windows-kvm-base:<TAG> .
docker push <REGISTRY>/windows-kvm-base:<TAG>
```

无法直连 Docker Hub 时，用 `--build-arg` 换成可访问的基础镜像：

```bash
docker build -f image/Dockerfile -t <REGISTRY>/windows-kvm-base:<TAG> \
  --build-arg BASE_IMAGE=<MIRROR>/library/alpine:3.20 .
```

构建完成后做一次自检，确认固件与工具都在位（固件软链断了虚拟机会起不来）：

```bash
docker run --rm --entrypoint sh <REGISTRY>/windows-kvm-base:<TAG> -c '
  for f in /usr/share/OVMF/OVMF_CODE.fd /usr/share/OVMF/OVMF_VARS.fd; do
    [ -e "$f" ] && echo "OK $f" || echo "MISSING $f";
  done
  qemu-system-x86_64 --version | head -1
  ls /opt/winvm'
```

参考构建结果：QEMU 9.0.2、Python 3.12、`/opt/winvm/` 下有 `launch-winvm.sh` 与 `winvm-qmp.py`，
两个 OVMF 固件文件均存在。

镜像里**不含 Windows 母盘**。母盘通过云盘 PVC（推荐）或宿主目录提供。

## 准备母盘

1. 用任意方式安装 Windows（可先用本镜像以 qcow2 文件方式启动安装，或从已有 Windows 云盘导入）。
2. 安装支持该 GPU 的 NVIDIA 驱动，确认 `nvidia-smi` 的 Driver-Model 为 `WDDM`。
3. 开启远程桌面、设置账号密码、放行防火墙。
4. 把 `guest-exec-server.ps1` 拷进虚拟机，执行一次安装：

   ```powershell
   powershell -ExecutionPolicy Bypass -File C:\winvm\guest-exec-server.ps1 -Install
   ```

   它会注册为开机自启的计划任务（SYSTEM 身份），并立即启动。
5. 保存配套的 `OVMF_VARS.fd`（含 Windows Boot Manager 启动项）到节点的工作目录。
6. **干净关机**，然后对母盘打快照。之后所有克隆盘都自带该服务。

验证：虚拟机启动后在容器内执行

```bash
curl -s 'http://127.0.0.1:15000/?cmd=hostname'
```

应返回主机名并以 `rc=0` 结尾。

## 安全提示

该命令服务无认证，只应通过 QEMU 用户态网络的 hostfwd 暴露（仅宿主/该 Pod 可访问）。
不要把 guest 的 5000 端口桥接到公网。生产环境请自行增加认证或来源限制。

脚本已做一层收敛：启动时若检测到 QEMU 用户态网络分配的 `10.0.2.15`，就**只绑这个地址**；
检测不到（例如您改成桥接或自定义网段）才回落到全网卡，并在 `exec-server.log` 里打一条 WARNING。
这样即使虚拟机被接到其它网络，命令服务也不会默认对外可达。
