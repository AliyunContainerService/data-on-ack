# 虚拟机容器镜像：提供 QEMU、UEFI 固件与操作虚拟机所需的工具。
# Windows 母盘不放进镜像，由云盘（PVC）或宿主目录提供，见 image/README.md。
# 基础镜像可用 --build-arg 覆盖，便于在无法直连 Docker Hub 的网络环境构建。
ARG BASE_IMAGE=alpine:3.20
FROM ${BASE_IMAGE}

RUN apk add --no-cache \
      qemu-system-x86_64 \
      qemu-img \
      ovmf \
      python3 \
      curl \
      bash \
      socat \
      util-linux \
      coreutils

# OVMF 在 Alpine 下的路径与 Debian 系不同，统一软链到脚本默认路径。
# 说明：Alpine 的 ovmf 包提供 4 MiB 合并镜像 OVMF.fd，以及拆分的
# OVMF_CODE.fd（3653632 字节）与 OVMF_VARS.fd（540672 字节），两者合计正好 4 MiB。
# 下面的 *_4M.fd 别名只为兼容按 Debian 命名查找固件的脚本，不代表另有 4 MiB 的 CODE 文件。
RUN mkdir -p /usr/share/OVMF && \
    for f in OVMF_CODE.fd OVMF_VARS.fd; do \
      src="$(find /usr/share -name "$f" | head -1)"; \
      [ -n "$src" ] && ln -sf "$src" "/usr/share/OVMF/$f" || true; \
    done && \
    ln -sf /usr/share/OVMF/OVMF_CODE.fd /usr/share/OVMF/OVMF_CODE_4M.fd && \
    ln -sf /usr/share/OVMF/OVMF_VARS.fd /usr/share/OVMF/OVMF_VARS_4M.fd

# 构建上下文是组件根目录 windows-gpu-vm/，脚本在 scripts/ 下：
#   docker build -f image/Dockerfile -t <IMAGE> .
COPY scripts/launch-winvm.sh scripts/winvm-qmp.py /opt/winvm/
RUN chmod +x /opt/winvm/launch-winvm.sh

WORKDIR /opt/winvm
CMD ["/bin/bash", "/opt/winvm/launch-winvm.sh"]
