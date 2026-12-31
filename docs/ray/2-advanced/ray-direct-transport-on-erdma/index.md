---
title: "在 eRDMA 上运行 Ray Direct Transport（RDT）"
layout: default
parent: "Ray 高级实践"

---

# 在 eRDMA 上运行 Ray Direct Transport（RDT）

Ray Direct Transport（RDT）是 Ray 2.57 引入的能力，可以在 Actor 之间直接传输 GPU 张量，无需经过 Ray 对象存储。常规路径需要把张量从显存拷贝到 host 内存、序列化后写入对象存储，再由接收端反序列化；使用 RDT 时，张量始终留在显存中，通过高性能传输后端——NCCL、GLOO 或 NIXL——以点对点方式发送。

弹性 RDMA（eRDMA）是阿里云在普通 ECS（Elastic Compute Service）实例上提供的 RDMA 网络。借助 eRDMA，标准的 ACK（Container Service for Kubernetes）GPU 节点池即可获得跨节点的 RDMA 级 GPU 到 GPU 传输，无需专用的 InfiniBand 集群。

本文介绍如何完成以下操作：

1. 使用集群内的 BuildKit 构建包含 eRDMA 用户态组件的 Ray 镜像。
2. 部署 RayCluster，使 GPU worker 申请 `aliyun/erdma` 资源。
3. 运行 RDT 示例，在两个节点之间传输 512 MiB 的 GPU 张量，并确认流量确实经过了 RDMA 链路。

本文的命令与实测数据均来自 ACK 1.36、KubeRay 1.5.1、Ray 2.57.0 环境，测试节点为两个支持 eRDMA 的 GPU 节点。

> **说明：** 在 eRDMA 上请设置 `tensor_transport="nccl"`。NIXL 后端无法直接使用预构建的软件包：NIXL 的 UCX（Unified Communication X）后端需要 UD（unreliable datagram）队列对来建立 RC（reliable connection）队列对，而 eRDMA 不支持 UD，会报 `uct_iface_open(ud_verbs/erdma_0:1) failed: Address not valid`。各后端的可用性与性能对比参见[传输后端](#传输后端)一节，NIXL 的变通方案参见 [`nixl/`](./nixl/index.md)。

## 前提条件

- 已创建 [ACK 托管版集群](https://help.aliyun.com/zh/ack/ack-managed-and-ack-dedicated/user-guide/create-an-ack-managed-cluster-2)。
- 已在集群中安装 [KubeRay Operator 组件](https://help.aliyun.com/zh/ack/cloud-native-ai-suite/use-cases/ack-install-kuberay-components)。
- 已准备支持 eRDMA 的 GPU 节点池，并已为节点 [配置 eRDMA 网卡](https://help.aliyun.com/zh/ecs/user-guide/configure-erdma-on-an-enterprise-level-instance)。
- 已安装 `ack-erdma-controller` 组件，使节点上报 `aliyun/erdma` 扩展资源。
- 已准备一个可推送的容器镜像仓库，并在集群中创建该仓库对应的 `kubernetes.io/dockerconfigjson` 类型 Secret。

确认至少有两个 GPU 节点同时上报 GPU 和 eRDMA 资源：

```bash
kubectl get nodes -o custom-columns='NAME:.metadata.name,GPU:.status.capacity.nvidia\.com/gpu,ERDMA:.status.capacity.aliyun/erdma'
```

输出示例：

```
NAME                   GPU   ERDMA
cn-beijing.10.0.5.75   8     400
cn-beijing.10.0.5.76   8     400
```

如果某个节点的 `ERDMA` 列为空，检查该节点上的 `alibabacloud-erdma-agent` Pod。常见原因是内核升级后 `erdma` 内核模块加载失败。

### 检查 memlock 限制

RDMA 队列对依赖 pinned（锁定）内存，因此容器需要不受限的 `RLIMIT_MEMLOCK`。Kubernetes 不提供 Pod 级别的该项配置，容器直接继承 containerd 的限制。如果 containerd 使用 systemd 的默认值 64 KiB，Pod 内所有 `ibv_create_qp` 调用都会因 `ENOMEM` 失败，NCCL 报以下错误：

```
NCCL WARN Call to ibv_create_qp failed with error Unknown error -12
```

在每个运行 Ray worker 的节点上检查该限制：

```bash
systemctl show containerd -p LimitMEMLOCK
```

如果输出不是 `infinity`，修改配置并重启 containerd。重启 containerd 不会终止已运行的容器，之后新建的容器才会应用新的限制：

```bash
mkdir -p /etc/systemd/system/containerd.service.d
printf '[Service]\nLimitMEMLOCK=infinity\n' > /etc/systemd/system/containerd.service.d/10-memlock.conf
systemctl daemon-reload
systemctl restart containerd
```

修改后，在 Ray worker Pod 内执行 `ulimit -l`，输出应为 `unlimited`。

## 构建包含 eRDMA 用户态组件的 Ray 镜像

官方 `rayproject/ray-llm` 镜像不包含 `libibverbs` 的 `erdma` provider，容器内的进程因此看不到 eRDMA 设备。本目录的 [`Dockerfile`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/Dockerfile) 以 Ray 2.57.0 基础镜像为起点，从阿里云 eRDMA APT 源安装用户态组件（`libibverbs1`、`ibverbs-providers`、`ibverbs-utils`、`librdmacm1`），并安装一个在 eRDMA 上可用的 NCCL 版本。

建议在集群内使用 BuildKit 构建镜像，原因有两点：eRDMA APT 源（`mirrors.cloud.aliyuncs.com`）只能在 VPC 内访问；从 ECS 实例拉取和推送数 GB 的 Ray 镜像，速度明显快于在本地机器上操作。

> **说明：** 本文以 `rayproject/ray-llm:2.57.0-py312-cu130` 指代基础镜像。如果节点无法访问 `docker.io`（例如中国内地地域），请改用同一镜像的副本，并确保节点可以拉取该副本。本文测试所用的副本仓库只提供拉取权限，因此构建出的镜像需要推送到你自己拥有的仓库。请把所有命令中的镜像仓库地址和 Secret 名称替换为你自己的值。

> **注意：** PyTorch 2.11 自带的 NCCL 2.28.9 在探测 eRDMA 设备时会 segfault 在 `ncclNetInit()` 中，NCCL 2.28.7 存在同样的问题。NCCL 2.28.3、2.29.7 和 2.30.7 可以正常工作，因此 Dockerfile 安装了 `nvidia-nccl-cu13==2.30.7`。跳过这一步，eRDMA 上的所有 NCCL 任务都会以 `SIGSEGV ... ncclNetInit()` 崩溃。

### 部署 BuildKit

[`buildkitd.yaml`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/buildkitd.yaml) 以 Deployment 和 Service 的形式部署 `buildkitd` 守护进程，并挂载 200 GiB 云盘存放构建缓存：解压 Ray 基础镜像需要 100 GiB 以上的空间，缺少这块云盘时，Pod 会因耗尽节点临时存储而被驱逐。该文件同时部署了挂载 `buildctl` 和镜像仓库凭证的 `buildkit-client` Pod：

```bash
kubectl apply -f buildkitd.yaml
kubectl wait --for=condition=Ready pod -l app=buildkitd --timeout=600s
kubectl wait --for=condition=Ready pod/buildkit-client --timeout=600s
```

客户端 Pod 需要两个仓库的凭证：从基础镜像仓库拉取，向自己的仓库推送。如果两个仓库的凭证不同，可以把两份 Docker 配置合并为一个 Secret：

```bash
kubectl get secret <your-pull-secret> -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d > /tmp/a.json
kubectl get secret <your-push-secret> -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d > /tmp/b.json
jq -s '{auths: (.[0].auths + .[1].auths)}' /tmp/a.json /tmp/b.json > /tmp/merged.json
kubectl create secret generic buildkit-push-creds --from-file=config.json=/tmp/merged.json
```

### 构建并推送镜像

```bash
IMAGE=<your-registry>/ray-llm:2.57.0-py312-cu130-erdma

kubectl exec buildkit-client -- mkdir -p /ctx
kubectl cp Dockerfile buildkit-client:/ctx/Dockerfile
kubectl exec buildkit-client -- buildctl --addr tcp://buildkitd:1234 build \
  --frontend dockerfile.v0 \
  --local context=/ctx \
  --local dockerfile=/ctx \
  --output type=image,name=$IMAGE,push=true \
  --progress plain
```

以下输出已省略部分内容。首次构建约需 20 分钟，大部分时间用于拉取和推送约 11 GiB 的镜像层：

```
#6 [2/3] RUN apt-get update -qq && apt-get install -y -qq wget ...
#6 DONE 42.6s
#7 [3/3] RUN pip install --no-cache-dir ... nvidia-nccl-cu13==2.30.7
#7 DONE 38.1s
#8 exporting to image
#8 pushing layers 484.0s done
#8 pushing manifest for <your-registry>/ray-llm:2.57.0-py312-cu130-erdma
#8 DONE 485.1s
```

如果推送时报 `insufficient_scope: authorization failed`，说明当前凭证对该仓库只有拉取权限，请推送到你自己拥有的仓库。

## 部署 RayCluster

[`ray-cluster-erdma.yaml`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/ray-cluster-erdma.yaml) 创建一个由纯 CPU head 和 2 个 GPU worker 组成的 RayCluster。与普通 RayCluster 相比，以下 eRDMA 相关配置必不可少：

- worker 在 `nvidia.com/gpu: 1` 之外还申请 `aliyun/erdma: 1`。
- worker 设置 `hostNetwork: true`、`hostIPC: true` 和 `dnsPolicy: ClusterFirstWithHostNet`，并添加 `IPC_LOCK` capability，使 `libibverbs` 能够锁定内存。
- 通过环境变量把 NCCL 指向 eRDMA 设备：`NCCL_IB_DISABLE=0`、`NCCL_IB_HCA=erdma_0`、`NCCL_SOCKET_IFNAME=eth0`。
- head 同时设置 `num-cpus: "0"` 和 `num-gpus: "0"`。head 容器没有 GPU 上限，因此可以看到所在节点的全部 GPU。如果不设置 `num-gpus: "0"`，Ray 会把这些 GPU 上报为可调度资源，GPU Actor 就可能被调度到没有 eRDMA 设备的 Pod 上。
- `nodeSelector` 指向支持 eRDMA 的 GPU 节点。请按你的节点池调整选择器中的节点标签。

```bash
kubectl apply -f ray-cluster-erdma.yaml
kubectl get pods -l ray.io/cluster=ray-erdma-cluster -o wide
```

输出示例：

```
NAME                                       READY   STATUS    RESTARTS   AGE   IP          NODE
ray-erdma-cluster-gpu-erdma-worker-nldp2   1/1     Running   0          2m1s  10.0.5.76   cn-beijing.10.0.5.76
ray-erdma-cluster-gpu-erdma-worker-zttzj   1/1     Running   0          2m1s  10.0.5.75   cn-beijing.10.0.5.75
ray-erdma-cluster-head-9v5sd               1/1     Running   0          2m1s  10.0.5.82   cn-beijing.10.0.5.76
```

### 在 worker 内验证 eRDMA

```bash
WORKER=$(kubectl get pod -l ray.io/cluster=ray-erdma-cluster,ray.io/node-type=worker -o jsonpath='{.items[0].metadata.name}')
kubectl exec $WORKER -c ray-worker -- bash -lc 'ulimit -l; ibv_devinfo -d erdma_0 | head -12'
```

输出中的 `unlimited` 表示 memlock 不受限，`PORT_ACTIVE` 表示 eRDMA 端口已就绪：

```
unlimited
hca_id: erdma_0
        transport:                      eRDMA (0)
        fw_ver:                         0.2.0
        ...
                port:   1
                        state:                  PORT_ACTIVE (4)
                        link_layer:             Ethernet
```

同时确认固定版本的 NCCL 已打入镜像：

```bash
kubectl exec $WORKER -c ray-worker -- bash -lc 'python -c "import torch, cupy.cuda.nccl as n; print(n.get_version())"'
# 23007
```

## 运行 RDT 示例

[`rdt_nccl_demo.py`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/rdt_nccl_demo.py) 创建一个 `Producer` Actor 和一个 `Consumer` Actor，并通过 `STRICT_SPREAD` 放置组把它们调度到不同节点。producer 的方法用 `@ray.method(tensor_transport="nccl")` 标注，返回一个 512 MiB 的 CUDA 张量。Ray 使用 NCCL 经 eRDMA 直接完成 GPU 到 GPU 传输，而不经过对象存储：

```python
@ray.remote(num_gpus=1)
class Producer:
    @ray.method(tensor_transport="nccl")
    def make_tensor(self, n: int):
        return torch.ones(n, dtype=torch.float32, device="cuda")


# 接收端 Actor 同样需要 enable_tensor_transport=True
@ray.remote(num_gpus=1, enable_tensor_transport=True)
class Consumer:
    def consume(self, tensor: torch.Tensor):
        ...


create_collective_group([producer, consumer], backend="nccl")
```

以下两项要求很容易被忽略：

- 接收端必须设置 `enable_tensor_transport=True`。只有声明了 tensor transport 的 Actor 才会启动处理 RDT 接收的后台线程。缺少该线程时，接收操作会排在 `consume()` 之后，而 `consume()` 本身正阻塞等待张量，传输最终以 `ObjectRef ... not found in RDT object store after 60.0s` 失败。
- NCCL 后端需要用 `ray.experimental.collective.create_collective_group` 为参与传输的 Actor 显式创建 collective group。

在 head Pod 上运行示例：

```bash
HEAD=$(kubectl get pod -l ray.io/cluster=ray-erdma-cluster,ray.io/node-type=head -o jsonpath='{.items[0].metadata.name}')
kubectl cp rdt_nccl_demo.py $HEAD:/tmp/rdt_nccl_demo.py -c ray-head
kubectl exec $HEAD -c ray-head -- python /tmp/rdt_nccl_demo.py
```

```
producer node=c59eae7f8c63a1f51638d8c2554486ef4288e98408cd6b39d009b12e gpu=<device-name>
consumer node=2ef590a9e0e27dc130d85579fb46e1ce6c09d0903027d2c0419b39c8 gpu=<device-name>
iter 0: 512 MiB -> cuda:0 in 747.3 ms (0.67 GiB/s), checksum OK
iter 1: 512 MiB -> cuda:0 in 43.5 ms (11.51 GiB/s), checksum OK
iter 2: 512 MiB -> cuda:0 in 42.2 ms (11.84 GiB/s), checksum OK
RDT over eRDMA: OK
```

第一轮包含建立 NCCL communicator 的开销。稳态下，512 MiB 跨节点传输耗时约 42 ms，折合 11.8 GiB/s。这并非链路上限：测试环境的每个节点有两块 eRDMA 网卡，合计约 380 Gbps，在单块网卡上实测基于 WRITE 的传输可达 20.4 GiB/s（见 [`nixl/`](./nixl/index.md)）。因此，未开启 GPUDirect RDMA 且只使用单块网卡的 NCCL 路径，大约只用掉了一块网卡带宽的一半。

### 确认流量经过 eRDMA

RDMA 路径不可用时，NCCL 会静默回退到 TCP，因此需要查看设备计数器。在 producer 所在节点上，分别在运行前后读取一次计数器：

```bash
kubectl exec $WORKER -c ray-worker -- cat /sys/class/infiniband/erdma_0/ports/1/hw_counters/hw_tx_bytes_cnt
```

三次 512 MiB 传输在设备上产生 1.53 GiB 流量：

```
eRDMA tx during RDT run: 1.53 GiB
```

作为对照，设置 `NCCL_IB_DISABLE=1` 强制 NCCL 使用 socket 后再运行一次。任务依然成功，但 eRDMA 计数器没有变化：

```
TCP-run eRDMA tx delta: 0.000 GiB
```

worker 内的 NCCL 日志是另一个观察点。示例设置 `NCCL_DEBUG=INFO`，日志写入 `/tmp/nccl-*.log`：

```
NET/IB : Using [0]erdma_0:1/RoCE [RO]; OOB eth0:10.0.5.76<0>
NET/IB: ncclIbReceiverQpsCreateToRts: QP created: port=1 dev=0 devName=erdma_0 ...
```

如需区分“eRDMA 或 NCCL 本身的问题”与“Ray RDT 配置的问题”，可以在不经过 Ray 的情况下运行一次 NCCL：[`erdma-nccl-check-pods.yaml`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/erdma-nccl-check-pods.yaml) 在两个 eRDMA 节点上各部署一个普通 Pod，[`nccl_allreduce_check.py`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nccl_allreduce_check.py) 在两者之间运行两个 rank 的 `all_reduce`，用法见脚本的 docstring。在实测环境中，0.5 GiB 的 `all_reduce` 经 eRDMA 耗时约 80–90 ms；设置 `NCCL_IB_DISABLE=1` 后耗时接近，但设备计数器保持不变，据此可以区分两条路径。

## 传输后端

RDT 在 eRDMA 上支持以下传输后端：

- **NCCL：** 推荐使用的后端，GPU 到 GPU 吞吐约 11.5 GiB/s。
- **NIXL：** 无法直接使用预构建的软件包。软件包自带一份 UCX 和一份改名后的 `libibverbs`，UCX 因此完全看不到 RDMA 设备。把软件包指向系统的 `libibverbs` 之后，UCX 的 `rc_verbs` 传输仍会创建共享接收队列（SRQ），而 eRDMA 不支持 SRQ（`ibv_create_srq() failed: Operation not supported`）。你可以改用阿里云的 eRDMA patch 重新编译 UCX，或者从源码构建带 Mooncake 后端的 NIXL，两种方法的做法与实测数据见 [`nixl/`](./nixl/index.md)。NIXL over UCX 的 GPU 间传输约 0.84 GiB/s，NCCL 约 11.5 GiB/s，因此仅在技术栈确有需要时选择 NIXL。
- **GLOO：** 可用，但属于 CPU 传输。张量需要先拷贝到 host 内存，这抵消了 RDT 对 GPU 张量的收益。

## 使用限制

- **对象可变性：** 与常规 Ray 对象不同，通过 RDT 传递的张量不会被拷贝，producer 和 consumer 可能引用同一块显存。返回张量之后不要再修改它。参见 [RDT object mutability](https://docs.ray.io/en/latest/ray-core/direct-transport/direct-transport.html#object-mutability)。
- **回退到对象存储：** 在 driver 或非 GPU 进程中对 RDT 对象引用调用 `ray.get`，会回退到对象存储并拷贝数据。热路径请保持 Actor 到 Actor。
- **不支持 GPUDirect RDMA：** 测试环境的节点会报 `NET/IB : GPU Direct RDMA Disabled for HCA 0 'erdma_0'`，数据仍需经 host 内存中转。由于 PCIe 带宽远高于网卡带宽，且 NCCL 会将中转拷贝与网络传输重叠，此处的开销较小。如果中转实现未经优化，吞吐会降至 1 GiB/s 以下，NIXL over UCX 即属此情况（见 [`nixl/`](./nixl/index.md)）。
- **每个节点一个 worker Pod：** `hostNetwork: true` 意味着每个节点最多运行一个 Ray worker Pod，`replicas` 应按节点数设置。
- **每个后端一个 collective group：** 一个 Actor 同一时间对每种后端只能加入一个 collective group。传输失败时 Ray 会销毁该 group，失败的运行可能残留未清理的 `NCCLUniqueIDStore` Actor，重试前先清理这些 Actor。

## 清理资源

删除 RayCluster 和 BuildKit 相关工作负载：

```bash
kubectl delete -f ray-cluster-erdma.yaml
kubectl delete -f buildkitd.yaml
```

## 后续步骤

- [在 eRDMA 上使用 NIXL](./nixl/index.md)：让 NIXL 传输后端在 eRDMA 上工作，并了解该路径上限制 GPU 吞吐的组件。
- [部署并使用基础 RayCluster](../../1-user-guide/1-set-up-a-basic-raycluster/index.md)：在不需要 RDMA 传输的场景下部署和使用 RayCluster。
