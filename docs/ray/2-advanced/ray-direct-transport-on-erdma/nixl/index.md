---
title: "在 eRDMA 上使用 NIXL"
layout: default
parent: "在 eRDMA 上运行 Ray Direct Transport（RDT）"

---

# 在 eRDMA 上使用 NIXL

主文档使用 NCCL 作为 Ray Direct Transport（RDT）的传输后端，因为 NIXL 无法在 eRDMA 上直接使用预构建的软件包。本文记录让 NIXL 在 eRDMA 上工作所需的步骤与实测结果。两种方案均在两个支持 eRDMA 的 GPU 节点上验证通过，每个节点有两块 eRDMA 网卡，合计约 380 Gbps。

## 在集群内构建镜像

下文的全部工作都已经由本目录的 [`Dockerfile`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/Dockerfile) 编译进镜像。应用 [`build-job.yaml`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/build-job.yaml)，即可在集群内构建该镜像：

```bash
kubectl apply -f build-job.yaml     # 创建上下文 PVC 和 Job
kubectl logs -f job/nixl-image-build
```

构建以 Job 而非 `kubectl exec` 的方式运行，本地网络断开也不会中断构建。BuildKit 缓存命中时，构建约需 10 分钟。

开始之前，先把源码 tarball 复制到上下文 PVC。集群内无法访问 GitHub，因此 Dockerfile 头部列出了每个文件及其下载地址。

构建出的镜像已包含 `/opt/ucx-erdma`、`/opt/nixl`、`libtransfer_engine.so`，以及打过 patch 的 UCX 所需的 `UCX_*` 环境变量，`ucx_perftest` 与 `import nixl` 可以直接使用。

[`build_ucx_erdma.sh`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/build_ucx_erdma.sh) 和 [`build_nixl_mooncake.sh`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/build_nixl_mooncake.sh) 在运行中的 Pod 内重复同样的步骤，便于你在调整编译参数时反复验证。

## 预构建 NIXL 软件包失败的原因

预构建的 `nixl` 和 `nixl-cu13` wheel 自带一份 UCX（Unified Communication X，版本 1.21）和一份改名后的 `libibverbs`，由此产生两个问题：

1. wheel 自带的 `libibverbs` 没有 provider 配置，UCX 完全看不到 RDMA 设备，并报 `network device 'erdma_0:1' is not available`。把该库指向系统的 `libibverbs` 即可解决：

   ```bash
   D=$(python -c "import nixl_cu13, os; print(os.path.dirname(nixl_cu13.__file__)+'.libs')")
   ln -sf /usr/lib/x86_64-linux-gnu/libibverbs.so.1 "$D"/libibverbs-*.so.*
   ```

2. UCX 的 `rc_verbs` 传输总会创建共享接收队列（SRQ），而 eRDMA 不支持 SRQ：

   ```
   UCX ERROR erdma_0: ibv_create_srq() failed: Operation not supported
   ```

   这个问题没有运行期的绕过方法，必须给 UCX 打 patch。

## 节点前提条件

两种方案都要求 eRDMA 驱动运行在兼容模式，并且驱动版本足够新，能够上报 SRQ 能力、支持 UD（unreliable datagram）模拟：

```bash
cat /sys/module/erdma/parameters/compat_mode        # 必须为 Y
ibv_devinfo -d erdma_0 -v | grep max_srq            # 必须大于 0
```

如果 `compat_mode` 为 `N`，或者 `max_srq` 为 0，重新安装并加载驱动：

```bash
wget http://mirrors.cloud.aliyuncs.com/erdma/env_setup.sh
bash env_setup.sh --url http://mirrors.cloud.aliyuncs.com/erdma/erdma_installer-1.5.4.tar.gz
rmmod erdma && modprobe erdma compat_mode=Y
printf 'options erdma compat_mode=Y\n' > /etc/modprobe.d/erdma-compat.conf
```

> **说明：** 如果节点上存在 OFED 源码目录 `/usr/src/ofa_kernel`，而运行中的内核使用内置的 `ib_core`，DKMS 会按 OFED 的符号编译，编译出的模块加载时报 `erdma: Unknown symbol ib_umem_get_peer`。解决办法是编译时先隐藏 OFED 目录：执行 `mv /usr/src/ofa_kernel /usr/src/ofa_kernel.hidden`，重新运行 `dkms build` 和 `dkms install`，然后把目录移回并执行 `depmod -a`。

同时确认 Pod 内 `ulimit -l` 输出 `unlimited`，做法参见主文档的 memlock 一节。

## 方案一：用 eRDMA patch 重新编译 UCX

阿里云提供了一个 UCX patch，把 SRQ 改为每个队列对（QP）独立的接收队列。[`build_ucx_erdma.sh`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/build_ucx_erdma.sh) 会应用该 patch 并完成编译。patch 针对 UCX 1.19.0 发布，但可以干净地应用到 1.21.0 上，而 1.21.0 正是 NIXL 1.3 编译所依赖的版本。

编译 UCX：

```bash
./build_ucx_erdma.sh 1.21.0 /opt/ucx121-erdma
```

在运行 NIXL 的每个环境中设置以下环境变量：

```bash
export UCX_RC_VERBS_USE_SRQ=n
export UCX_RC_VERBS_RX_CQ_LEN=131072
export UCX_UD_VERBS_TX_MIN_INLINE=128
export UCX_NET_DEVICES=erdma_0:1
```

使用 UCX 自带的 benchmark 在两个节点之间验证编译结果。`UCX_TLS` 列表中不含 `tcp`，因此只要能跑出结果，就说明流量经过了 eRDMA：

```bash
export UCX_TLS=rc_verbs,ud_verbs,self,sm
# 节点 A
/opt/ucx121-erdma/bin/ucx_perftest -c 0
# 节点 B
/opt/ucx121-erdma/bin/ucx_perftest <节点A的IP> -t tag_bw -s 8388608 -n 300 -c 1
```

```
Final:  300  1133.820  1135.543  1135.543  7045.09  7045.09  881  881
ucp_worker.c:1903 UCX INFO perftest inter-node cfg#0 tag(rc_verbs/erdma_0:1)
```

传输走 `rc_verbs/erdma_0:1`，速率为 7.0 GB/s。

### 让预构建 NIXL 软件包使用自编译的 UCX

wheel 中的 UCX 插件从 wheel 自身的 lib 目录加载 UCX，而 UCX 又从加载它的库所在目录查找 transport 模块，两处都需要重定向：

```bash
D=$(python -c "import nixl_cu13, os; print(os.path.dirname(nixl_cu13.__file__)+'.libs')")
for n in ucm ucp ucs uct; do ln -sf /opt/ucx121-erdma/lib/lib$n.so.0 "$D"/lib$n-*.so.0.0.0; done
for f in /opt/ucx121-erdma/lib/ucx/*.so; do ln -sf "$f" "$D/ucx/$(basename "$f")"; done
ln -sf /usr/lib/x86_64-linux-gnu/libibverbs.so.1 "$D"/libibverbs-*.so.*
```

需要满足两个条件：UCX 必须是 1.21 版本，因为 1.19 缺少插件所需的 `ucp_device_mem_list_release` 符号；编译时必须启用 `--enable-mt`，否则 NIXL 会报 `UCX library does not support multi-threading`。

如果你本来就要构建镜像，可以按照 [`build_nixl_mooncake.sh`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/build_nixl_mooncake.sh) 的做法，基于 `/opt/ucx121-erdma` 从源码构建 NIXL，从而跳过上述重定向步骤。

## 方案二：构建带 Mooncake 后端的 NIXL

Mooncake Transfer Engine 直接调用 verbs，且不使用 SRQ，因此在未打 patch 的环境中也能使用 eRDMA。NIXL 自带 Mooncake 插件，但预构建的 wheel 未包含该插件，而且该插件链接的 `libtransfer_engine.so` 并不在 PyPI 的 `mooncake-transfer-engine` 包中，因此 Mooncake 需要从源码构建。[`build_nixl_mooncake.sh`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/build_nixl_mooncake.sh) 会先构建 Mooncake，再构建同时包含 UCX 和 Mooncake 后端的 NIXL。

Mooncake 需要一个 metadata 服务，最简单的服务已随 pip 包提供：

```bash
python -m mooncake.http_metadata_server --port 18080
```

然后在每个节点上设置以下变量：

```bash
export NIXL_PLUGIN_DIR=/opt/nixl/lib/x86_64-linux-gnu/plugins
export LD_LIBRARY_PATH=/opt/nixl/lib/x86_64-linux-gnu:/opt/ucx121-erdma/lib:/usr/local/lib:$LD_LIBRARY_PATH
export MC_METADATA_SERVER=http://<metadata节点>:18080/metadata
export MC_PROTOCOL=rdma
```

绕开 NIXL，单独验证 transfer engine 也很有用。benchmark 二进制文件 `transfer_engine_bench` 位于 pip 包中：

```bash
# 预编译二进制需要 CUDA 12 运行时：pip install nvidia-cuda-runtime-cu12
transfer_engine_bench --mode=target    --use_vram=false --buffer_size=4294967296 \
  --protocol=rdma --device_name=erdma_0 --metadata_server=http://...:18080/metadata \
  --local_server_name=<A>:12420
transfer_engine_bench --mode=initiator --use_vram=false --buffer_size=4294967296 \
  --protocol=rdma --device_name=erdma_0 --metadata_server=http://...:18080/metadata \
  --segment_id=<A>:12420 --local_server_name=<B>:12421 --duration=10 \
  --operation=read --threads=12 --block_size=1048576
# Test completed: duration 10.39, batch count 241, throughput 2.90 GiB/s
```

两侧的 `--buffer_size` 至少要有 `threads * batch_size * block_size` 那么大，否则 initiator 会读到远端 segment 之外，所有请求都会失败。

## 跨节点验证 NIXL

[`nixl_check.py`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/nixl_check.py) 在两侧各注册一块 256 MiB 的 buffer，通过普通 TCP socket 交换 agent 元数据，然后发起一次 NIXL READ。两种后端都可以使用该脚本：

```bash
# target 侧
python nixl_check.py --role target    --backend UCX      --mem vram
# initiator 侧
python nixl_check.py --role initiator --backend UCX      --mem vram --peer <target-ip>
```

以下数据来自验证环境：传输 256 MiB，取 5 次运行中的最好成绩，跨节点。表中同时列出两个方向和两种内存类型，因为结果差异很大：

| 后端 | 内存类型 | READ | WRITE |
|---|---|---|---|
| UCX | DRAM | 2.7 GiB/s | 19-20 GiB/s |
| UCX | VRAM | 0.4-0.85 GiB/s | 0.3-0.9 GiB/s |
| Mooncake | DRAM | 4.1 GiB/s | 未测 |
| Mooncake | VRAM | 不支持 | 不支持 |

显存（VRAM）各行给出区间，因为相同配置反复运行的结果差异超过两倍；DRAM 两行的波动在几个百分点以内。

eRDMA 设备计数器的增量与传输量一致，可据此确认数据路径：

```bash
cat /sys/class/infiniband/erdma_0/ports/1/hw_counters/hw_rx_bytes_cnt
```

在挂载多张弹性网卡（ENI）的节点上，Mooncake 可能选中 `erdma_1`，因此两个设备的计数器都要查看。

## 确认流量经过 RDMA

UCX 会无提示地回退到 TCP，因此在采信上述数字之前，应先确认流量确实经过了 RDMA。[`verify_transport.sh`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/verify_transport.sh) 通过两种方式判定：一是在每次传输前后对比 eRDMA 设备的字节计数器，二是记录 UCX 在 `UCX_LOG_LEVEL=info` 输出中选择的 lane；随后使用仅允许 TCP 的传输列表重跑一遍作为对照。

```
RDMA-only TLS (no tcp in the list):
READ  dram  rc_verbs     2.71 GiB/s   erdma bytes 1.28 GiB (payload 1.25)  rma(rc_verbs/erdma_0:1)
WRITE dram  rc_verbs    19.34 GiB/s   erdma bytes 1.27 GiB (payload 1.25)  rma(rc_verbs/erdma_0:1)
READ  vram  rc_verbs     0.41 GiB/s   erdma bytes 1.37 GiB (payload 1.25)  rma(rc_verbs/erdma_0:1)
WRITE vram  rc_verbs     0.30 GiB/s   erdma bytes 1.32 GiB (payload 1.25)  rma(rc_verbs/erdma_0:1)

TCP-only TLS, for contrast:
READ  dram  tcp          3.64 GiB/s   erdma bytes 0.00 GiB (payload 1.25)  am(tcp/eth0)
WRITE dram  tcp          5.68 GiB/s   erdma bytes 0.00 GiB (payload 1.25)  am(tcp/eth0)
READ  vram  tcp          0.58 GiB/s   erdma bytes 0.00 GiB (payload 1.25)  am(tcp/eth0)
WRITE vram  tcp          0.54 GiB/s   erdma bytes 0.00 GiB (payload 1.25)  am(tcp/eth0)
```

RDMA 各行的计数器增量与传输量吻合，TCP 各行的增量均为 0，因此 RDMA 的数字可信。由此可以得出两点结论：

- 仅在 DRAM 的 WRITE 场景下 RDMA 占优，为 19.3 GiB/s，对照的 TCP 为 5.7 GiB/s。在 host 内存的单向 READ 上，普通 TCP 反而快于 eRDMA，为 3.6 GiB/s 对 2.7 GiB/s。
- 在显存场景下，TCP 在两个方向上都快于 eRDMA，为 0.54-0.58 GiB/s 对 0.30-0.41 GiB/s。`cuda_copy` 中转的开销占主导，底层网络的影响相对次要。

此外，TCP 需要一块以太网设备。当 `UCX_NET_DEVICES` 固定为 `erdma_0:1` 时，`tcp` 传输没有可用设备，backend 会直接创建失败。这一失败也说明 RDMA 各行的结果不可能由 TCP 产生。

## 吞吐量的限制因素

[`nixl_tuning_sweep.py`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/nixl_tuning_sweep.py) 扫描传输方向和描述符数量，上文的数据即由该脚本产生。评估 NIXL 的性能之前，需注意以下四点。

**瓶颈是 RDMA READ，而非 NIXL。** 256 MiB 的单向 READ 仅为 2.7 GiB/s，而同一套栈改用 WRITE 可达 20.4 GiB/s。原生 UCX 的结果与此一致，并且在同一原语上低于 NIXL：

```bash
ucx_perftest <peer> -t ucp_get    -s 8388608 -n 300 -c 1   #  1511 MB/s  RDMA READ
ucx_perftest <peer> -t tag_bw     -s 8388608 -n 300 -c 1   #  7035 MB/s  双边（rendezvous 走 WRITE）
ucx_perftest <peer> -t ucp_put_bw -s 8388608 -n 300 -c 1   # 16893 MB/s  RDMA WRITE
```

因此，仅测试 `initialize_xfer("READ", ...)` 的 benchmark（[`nixl_check.py`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/nixl_check.py) 即如此）大约只反映链路能力的八分之一。在 eRDMA 上传输大块数据时应使用 WRITE。

**没有 UCX 参数能改善显存路径。** [`ucx_knob_sweep.sh`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/ucx_knob_sweep.sh) 测试了所有显而易见的候选项：`UCX_RNDV_FRAG_SIZE`、`UCX_RNDV_FRAG_ALLOC_COUNT`、`UCX_RNDV_FRAG_MEM_TYPES`、`UCX_RNDV_SCHEME`、`UCX_CUDA_COPY_MAX_REG_RATIO`、`UCX_RC_VERBS_MAX_RD_ATOMIC`。它们都没有超出默认值的噪声范围，其中数项反而降至约一半：在 VRAM READ 场景下，`RNDV_FRAG_MEM_TYPES=cuda`、`RNDV_SCHEME=get_zcopy`、`MAX_RD_ATOMIC=16` 均落在 0.4 GiB/s 附近。同时使用两块 eRDMA 网卡（设置 `UCX_NET_DEVICES=erdma_0:1,erdma_1:1` 和 `UCX_MAX_RNDV_RAILS=2`）也无法工作：agent 可以正常创建，但首次传输即在 UCX 断言处崩溃，报 `ucp_rkey.c:1067 Assertion (&(ep->worker)->async)->signal.tid == ucs_get_tid() failed`。

**在飞请求数和描述符数量都没有影响。** `ucx_perftest` 分别使用 `-w 1`、`-w 8`、`-w 32` 的结果相差不到 1%（依次为 7035、7037、6953 MB/s）；把 NIXL 的传输拆分为 1、4、16、64 个描述符，结果同样不变。这两项是最直观的怀疑方向，但在此都不是原因。

**显存中转是主要瓶颈。** 缺少 GPUDirect RDMA 时，UCX 使用 `cuda_copy` 把每块 GPU buffer 经 host 内存中转，该路径在两个方向上都降至 0.26-0.84 GiB/s，比同一链路上 DRAM 的 WRITE 低一到两个数量级。这才是 NIXL 在 GPU 张量上低于 NCCL 的原因，而非网络本身：NCCL 自行实现中转，配有专门的 proxy 线程、预注册的 bounce buffer 和多条并行 channel，在相同两台节点之间可达 11.5 GiB/s。

作为参照，测试环境的每个节点有两块 eRDMA 网卡，合计约 380 Gbps，单块约 22 GiB/s。因此 20.4 GiB/s 的 DRAM WRITE 已接近单块网卡的上限，而 NCCL 的 11.5 GiB/s 只约为其一半。`/sys/class/infiniband/erdma_0/ports/1/rate` 报告的 `100 Gb/sec (4X EDR)` 是 IB 风格的名义编码，并非真实上限。

> **说明：** NIXL 在本端队列排空后即将 WRITE 标记为 `DONE`，因此单次计时可能超过线速。上述 WRITE 数字以 NIXL notification 为准，只有数据实际到达对端后，对端才会收到通知。普通 TCP 往返无法用于验证传输路径，因为 socket 与 RDMA 路径之间没有顺序保证。

## 通过 RDT 使用 NIXL

[`rdt_nixl_vs_nccl.py`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/rdt_nixl_vs_nccl.py) 在两个不同节点上创建 GPU Actor，通过 RDT 传输 256 MiB 的 CUDA 张量，并对比三个后端。下表为稳态结果（256 MiB，GPU 到 GPU）：

| 传输后端 | iter 1 | iter 2 | 状态 |
|---|---|---|---|
| `tensor_transport="nixl"`（UCX 后端） | 4.5 GiB/s | **6.2 GiB/s** | 可用 |
| `tensor_transport="nixl"`（Mooncake 后端） | — | — | 段错误 |
| `tensor_transport="nccl"`（GPUDirect RDMA） | 10.5 GiB/s | **11.0 GiB/s** | 可用 |

NIXL 搭配 Mooncake 的失败源于 Ray 侧的限制。Ray 2.57 的 `nixl_tensor_transport.py` 第 215 行把后端选择硬编码为 `return "LIBFABRIC" if _is_efa_available() else "UCX"`，仅支持 UCX 和 LIBFABRIC（AWS Elastic Fabric Adapter），没有 Mooncake 分支。即使移除 UCX 插件，Ray 仍会以 `backend=UCX` 注册显存，底层报 `no available backends for mem type 'VRAM_SEG'` 而失败。这不是 Mooncake 或 eRDMA 的问题：在 Ray 之外，本目录的 `nixl_check.py` 和 `nixl_tuning_sweep.py` 单独使用 Mooncake 后端即可达到 GPU WRITE 19 GiB/s、GPU READ 12 GiB/s。

在 Ray 内可以端到端运行的 NIXL over UCX 路径为 6.2 GiB/s，NCCL 为 11.0 GiB/s，即 NIXL 约为 NCCL 的 56%。瓶颈在于 UCX 的 `get_zcopy` 实现每次仅允许一个 RDMA READ 在飞（参见[吞吐量的限制因素](#吞吐量的限制因素)），而硬件可以达到该速率的四倍（`ib_read_bw -q 4` 为 215 Gb/s）。若未来的 UCX 支持多个 outstanding READ 流水线，这一差距有望缩小。

## 使用限制

- 在 Ray 中传输 GPU 张量时，NCCL 搭配 GPUDirect RDMA 仍然是吞吐最高的方案：11 GiB/s，而 NIXL over UCX 为 6.2 GiB/s。仅在技术栈确有需要时使用 NIXL，例如 vLLM 的 prefill 与 decode（PD）分离。
- 由于上文所述的硬编码后端选择，NIXL 搭配 Mooncake 在 Ray 内不可用。在 Ray 之外，它提供了实测最高的吞吐，GPU WRITE 达 19 GiB/s。如果确实需要在 Ray 内使用 Mooncake，构建 NIXL 时只在插件目录保留 `libplugin_Mooncake.so`（移除 `libplugin_UCX.so`），并修改 Ray 的后端选择逻辑。
- 上文的显存性能数据依赖 GPUDirect RDMA。缺少 GPUDirect RDMA 时，VRAM 路径会降至 1 GiB/s 以下，例如 erdma 模块基于内置 ib_core 重新编译、丢失 `ib_umem_get_peer` 的情况。节点需要使用原厂 OFED RDMA 栈，并加载 `nvidia_peermem`。
- 两种方案都依赖打过 patch 的 UCX 或从源码构建的 Mooncake，因此仅在需要构建自定义镜像时才值得采用，这正是 [`Dockerfile`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/Dockerfile) 与 [`build-job.yaml`](https://github.com/AliyunContainerService/data-on-ack/blob/main/ray/2-advanced/ray-direct-transport-on-erdma/nixl/build-job.yaml) 所提供的能力。

## 后续步骤

- [在 eRDMA 上运行 Ray Direct Transport（RDT）](./index.md)：使用在 eRDMA 上更快的 NCCL 后端运行 RDT。
- [部署并使用基础 RayCluster](../../../1-user-guide/1-set-up-a-basic-raycluster/index.md)：在不需要 RDMA 传输的场景下部署和使用 RayCluster。
