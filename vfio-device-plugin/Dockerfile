# 多阶段构建：golang builder → 精简运行镜像（静态二进制，CGO 关闭）
# GOPROXY 与基础镜像均可通过 --build-arg 覆盖，便于在不同网络环境复现构建。
ARG GO_BUILDER_IMAGE=golang:1.23-alpine
ARG RUNTIME_IMAGE=alpine:3.20
FROM ${GO_BUILDER_IMAGE} AS builder
ARG GOPROXY=https://proxy.golang.org,direct
WORKDIR /src
ENV CGO_ENABLED=0 GOPROXY=${GOPROXY}
# 同时复制 go.mod 与 go.sum，按锁定版本构建（-mod=readonly），保证可复现。
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN go build -mod=readonly -trimpath -ldflags="-s -w" -o /out/vfio-dp .

FROM ${RUNTIME_IMAGE}
COPY --from=builder /out/vfio-dp /usr/local/bin/vfio-dp
# 必须以 root 运行：kubelet 的 /var/lib/kubelet/device-plugins 目录属 root:root 0750，
# 插件要在其中创建 unix socket。
# 出厂 DaemonSet：privileged:false + allowPrivilegeEscalation:false + readOnlyRootFilesystem:true
# + capabilities {drop:["ALL"], add:["SYS_ADMIN"]}，**仍不是特权容器**。
# SYS_ADMIN 默认已授予，且仅用于读取完整 PCI 配置空间做 MSI-X PBA 校验。
# 若自行去掉该能力：内核只返回前 64 字节配置空间，插件跳过 MSI-X 校验并打一次 Warn，
# 只剩 BAR 地址校验；此时「BAR 地址非 0 但 ReBAR 掉档导致 PBA 越界」这类坏卡会被判成健康。
USER 0
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/vfio-dp"]
