# NIXL on eRDMA

The main guide uses NCCL as the Ray Direct Transport (RDT) backend because NIXL doesn't work on eRDMA with the prebuilt packages. This page documents what it takes to make NIXL work on eRDMA, together with the measurements. Both approaches were validated on two GPU nodes that provide eRDMA, each with two eRDMA interfaces rated at about 380 Gbps in total.

## Build the image in the cluster

All of the work below is already compiled into an image by the [`Dockerfile`](Dockerfile) in this directory. To build that image in the cluster, apply [`build-job.yaml`](build-job.yaml):

```bash
kubectl apply -f build-job.yaml     # creates the context PVC and the Job
kubectl logs -f job/nixl-image-build
```

The build runs as a Job rather than through `kubectl exec` so that it continues even if your local network connection drops. With a warm BuildKit cache it takes about 10 minutes.

Before you start, copy the source tarballs to the context PVC. GitHub isn't reachable from inside the cluster, so the header of the Dockerfile lists every file and where to fetch it.

The resulting image contains `/opt/ucx-erdma`, `/opt/nixl`, `libtransfer_engine.so`, and the `UCX_*` variables that the patched stack requires, so `ucx_perftest` and `import nixl` work without additional setup.

To repeat the same steps interactively in a running pod, use [`build_ucx_erdma.sh`](build_ucx_erdma.sh) and [`build_nixl_mooncake.sh`](build_nixl_mooncake.sh). These scripts are the more convenient option while you iterate on build flags.

## Why the prebuilt NIXL packages fail

The prebuilt `nixl` and `nixl-cu13` wheels bundle their own UCX (Unified Communication X, version 1.21) and their own renamed copy of `libibverbs`. Two problems follow:

1. The bundled `libibverbs` has no provider configuration, so UCX detects no RDMA device at all and reports `network device 'erdma_0:1' is not available`. Point the bundled copy at the system library to fix this:

   ```bash
   D=$(python -c "import nixl_cu13, os; print(os.path.dirname(nixl_cu13.__file__)+'.libs')")
   ln -sf /usr/lib/x86_64-linux-gnu/libibverbs.so.1 "$D"/libibverbs-*.so.*
   ```

2. The `rc_verbs` transport of UCX always creates a shared receive queue (SRQ), and eRDMA doesn't implement SRQ:

   ```
   UCX ERROR erdma_0: ibv_create_srq() failed: Operation not supported
   ```

   There's no runtime workaround for this problem. You have to patch UCX.

## Node prerequisites

Both approaches require the eRDMA driver to run in compatibility mode, and a driver new enough to report SRQ capability and to support UD (unreliable datagram) emulation:

```bash
cat /sys/module/erdma/parameters/compat_mode        # must be Y
ibv_devinfo -d erdma_0 -v | grep max_srq            # must be greater than 0
```

If `compat_mode` is `N`, or if `max_srq` is 0, reinstall and reload the driver:

```bash
wget http://mirrors.cloud.aliyuncs.com/erdma/env_setup.sh
bash env_setup.sh --url http://mirrors.cloud.aliyuncs.com/erdma/erdma_installer-1.5.4.tar.gz
rmmod erdma && modprobe erdma compat_mode=Y
printf 'options erdma compat_mode=Y\n' > /etc/modprobe.d/erdma-compat.conf
```

> **Note:** On a node where OFED sources exist in `/usr/src/ofa_kernel` but the running kernel uses the in-tree `ib_core`, the DKMS build picks up the OFED symbols, and the resulting module then fails to load with `erdma: Unknown symbol ib_umem_get_peer`. Hide the OFED tree during the build: run `mv /usr/src/ofa_kernel /usr/src/ofa_kernel.hidden`, rerun `dkms build` and `dkms install`, move the tree back, and then run `depmod -a`.

Also confirm that `ulimit -l` returns `unlimited` inside the pod. For more information, see the memlock section of the main guide.

## Option 1: Rebuild UCX with the eRDMA patch

Alibaba Cloud publishes a UCX patch that replaces the SRQ with a receive queue for each queue pair (QP). [`build_ucx_erdma.sh`](build_ucx_erdma.sh) applies the patch and builds UCX. The patch targets UCX 1.19.0 but applies cleanly to 1.21.0, which is the version that NIXL 1.3 compiles against.

Build UCX:

```bash
./build_ucx_erdma.sh 1.21.0 /opt/ucx121-erdma
```

Set the following environment variables wherever you run NIXL:

```bash
export UCX_RC_VERBS_USE_SRQ=n
export UCX_RC_VERBS_RX_CQ_LEN=131072
export UCX_UD_VERBS_TX_MIN_INLINE=128
export UCX_NET_DEVICES=erdma_0:1
```

To verify the build, run UCX's own benchmark between two nodes. The `UCX_TLS` list excludes `tcp`, so any result at all proves that the traffic used eRDMA:

```bash
export UCX_TLS=rc_verbs,ud_verbs,self,sm
# node A
/opt/ucx121-erdma/bin/ucx_perftest -c 0
# node B
/opt/ucx121-erdma/bin/ucx_perftest <node-A-ip> -t tag_bw -s 8388608 -n 300 -c 1
```

```
Final:  300  1133.820  1135.543  1135.543  7045.09  7045.09  881  881
ucp_worker.c:1903 UCX INFO perftest inter-node cfg#0 tag(rc_verbs/erdma_0:1)
```

The transfer runs over `rc_verbs/erdma_0:1` at 7.0 GB/s.

### Point the prebuilt NIXL wheel at your UCX build

The UCX plugin in the wheel loads UCX from the `lib` directory of the wheel itself, and UCX in turn loads its transport modules from the directory that contains the library it was loaded from. Redirect both:

```bash
D=$(python -c "import nixl_cu13, os; print(os.path.dirname(nixl_cu13.__file__)+'.libs')")
for n in ucm ucp ucs uct; do ln -sf /opt/ucx121-erdma/lib/lib$n.so.0 "$D"/lib$n-*.so.0.0.0; done
for f in /opt/ucx121-erdma/lib/ucx/*.so; do ln -sf "$f" "$D/ucx/$(basename "$f")"; done
ln -sf /usr/lib/x86_64-linux-gnu/libibverbs.so.1 "$D"/libibverbs-*.so.*
```

Two requirements apply. The UCX build must be version 1.21, because 1.19 lacks the `ucp_device_mem_list_release` symbol that the plugin needs. The build must also be configured with `--enable-mt`, otherwise NIXL reports `UCX library does not support multi-threading`.

If you're producing an image anyway, build NIXL from source against `/opt/ucx121-erdma`, as [`build_nixl_mooncake.sh`](build_nixl_mooncake.sh) does. That approach avoids the redirection steps above.

## Option 2: Build NIXL with the Mooncake backend

The Mooncake Transfer Engine calls verbs directly and doesn't use SRQ, so it works on eRDMA with an unpatched stack. NIXL includes a Mooncake plugin, but the plugin isn't compiled into the wheels, and it links against `libtransfer_engine.so`, which the `mooncake-transfer-engine` package on PyPI doesn't provide. You have to build Mooncake from source. [`build_nixl_mooncake.sh`](build_nixl_mooncake.sh) builds Mooncake and then builds NIXL with both the UCX and Mooncake backends.

Mooncake needs a metadata service. The simplest service ships with the pip package:

```bash
python -m mooncake.http_metadata_server --port 18080
```

Then set the following variables on each node:

```bash
export NIXL_PLUGIN_DIR=/opt/nixl/lib/x86_64-linux-gnu/plugins
export LD_LIBRARY_PATH=/opt/nixl/lib/x86_64-linux-gnu:/opt/ucx121-erdma/lib:/usr/local/lib:$LD_LIBRARY_PATH
export MC_METADATA_SERVER=http://<metadata-node>:18080/metadata
export MC_PROTOCOL=rdma
```

To test the transfer engine on its own, without NIXL, run `transfer_engine_bench` from the pip package:

```bash
# CUDA 12 runtime is needed by the prebuilt binary: pip install nvidia-cuda-runtime-cu12
transfer_engine_bench --mode=target    --use_vram=false --buffer_size=4294967296 \
  --protocol=rdma --device_name=erdma_0 --metadata_server=http://...:18080/metadata \
  --local_server_name=<A>:12420
transfer_engine_bench --mode=initiator --use_vram=false --buffer_size=4294967296 \
  --protocol=rdma --device_name=erdma_0 --metadata_server=http://...:18080/metadata \
  --segment_id=<A>:12420 --local_server_name=<B>:12421 --duration=10 \
  --operation=read --threads=12 --block_size=1048576
# Test completed: duration 10.39, batch count 241, throughput 2.90 GiB/s
```

Set `--buffer_size` on both sides to at least `threads * batch_size * block_size`. Otherwise the initiator reads past the end of the remote segment and every request fails.

## Test NIXL between nodes

[`nixl_check.py`](nixl_check.py) registers a 256 MiB buffer on each side, exchanges the agent metadata over a plain TCP socket, and issues a NIXL READ. The script works with either backend:

```bash
# target
python nixl_check.py --role target    --backend UCX      --mem vram
# initiator
python nixl_check.py --role initiator --backend UCX      --mem vram --peer <target-ip>
```

The following measurements come from the validated setup: 256 MiB, best of five runs, between nodes. Both directions and both memory types are listed because the results differ widely:

| Backend  | Memory | READ           | WRITE           |
|----------|--------|----------------|-----------------|
| UCX      | DRAM   | 2.7 GiB/s      | 19-20 GiB/s     |
| UCX      | VRAM   | 0.4-0.85 GiB/s | 0.3-0.9 GiB/s   |
| Mooncake | DRAM   | 4.1 GiB/s      | not measured    |
| Mooncake | VRAM   | not supported  | not supported   |

The VRAM rows are ranges because repeated runs of the same configuration vary by more than a factor of two. The DRAM rows are stable to within a few percent.

The eRDMA device counters increase by the transferred volume, which confirms the data path:

```bash
cat /sys/class/infiniband/erdma_0/ports/1/hw_counters/hw_rx_bytes_cnt
```

On nodes with multiple elastic network interfaces (ENIs), Mooncake might select `erdma_1`, so check the counters of both devices.

## Confirm that traffic used RDMA

Check this before you rely on any of the numbers, because UCX falls back to TCP without warning. [`verify_transport.sh`](verify_transport.sh) decides in two ways: it compares the eRDMA device byte counters around each run, and it records the lane that UCX reports in its own `UCX_LOG_LEVEL=info` output. The script then repeats every measurement with a TCP-only transport list as a control.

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

The counters move by the payload volume on the RDMA rows and by nothing on the TCP rows, so the RDMA numbers are reliable. Two conclusions follow:

- RDMA wins only in the DRAM WRITE case, at 19.3 GiB/s against 5.7 GiB/s. For a one-sided READ of host memory, plain TCP is faster than eRDMA, at 3.6 GiB/s against 2.7 GiB/s.
- For GPU memory, TCP is faster than eRDMA in both directions, at 0.54-0.58 GiB/s against 0.30-0.41 GiB/s. The `cuda_copy` staging overhead dominates, so the underlying network has relatively little effect.

TCP also needs an Ethernet device. When `UCX_NET_DEVICES` is `erdma_0:1`, the `tcp` transport has no device to run on and backend creation fails outright. That failure is an extra check that the RDMA-only rows can't have used TCP.

## What limits throughput

[`nixl_tuning_sweep.py`](nixl_tuning_sweep.py) sweeps the transfer direction and the descriptor count, and produced the numbers above. The following four findings matter before you evaluate NIXL performance.

**The bottleneck is the RDMA READ operation, not NIXL.** A one-sided READ of 256 MiB reaches 2.7 GiB/s, while the same stack doing a WRITE reaches 20.4 GiB/s. Raw UCX confirms this, and is in fact slower than NIXL on the same primitive:

```bash
ucx_perftest <peer> -t ucp_get    -s 8388608 -n 300 -c 1   #  1511 MB/s  RDMA READ
ucx_perftest <peer> -t tag_bw     -s 8388608 -n 300 -c 1   #  7035 MB/s  two-sided (rendezvous WRITE)
ucx_perftest <peer> -t ucp_put_bw -s 8388608 -n 300 -c 1   # 16893 MB/s  RDMA WRITE
```

A benchmark that exercises only `initialize_xfer("READ", ...)`, as [`nixl_check.py`](nixl_check.py) does, therefore measures about one eighth of the link capacity. Use WRITE for bulk data on eRDMA.

**No UCX setting improves the GPU path.** [`ucx_knob_sweep.sh`](ucx_knob_sweep.sh) measures the obvious candidates: `UCX_RNDV_FRAG_SIZE`, `UCX_RNDV_FRAG_ALLOC_COUNT`, `UCX_RNDV_FRAG_MEM_TYPES`, `UCX_RNDV_SCHEME`, `UCX_CUDA_COPY_MAX_REG_RATIO`, and `UCX_RC_VERBS_MAX_RD_ATOMIC`. None of them exceeds the default beyond noise, and several halve throughput. `RNDV_FRAG_MEM_TYPES=cuda`, `RNDV_SCHEME=get_zcopy`, and `MAX_RD_ATOMIC=16` all land near 0.4 GiB/s on VRAM READ. Using both eRDMA interfaces, by setting `UCX_NET_DEVICES=erdma_0:1,erdma_1:1` and `UCX_MAX_RNDV_RAILS=2`, doesn't work either: the agent starts, but the first transfer aborts on the UCX assertion `ucp_rkey.c:1067 Assertion (&(ep->worker)->async)->signal.tid == ucs_get_tid() failed`.

**Neither the in-flight window nor the descriptor count matters.** `ucx_perftest` with `-w 1`, `-w 8`, and `-w 32` lands within 1% of itself (7035, 7037, and 6953 MB/s), and splitting the NIXL transfer into 1, 4, 16, or 64 descriptors changes nothing. These are the obvious candidates, but neither is the cause.

**Staging GPU memory is the primary bottleneck.** Without GPUDirect RDMA, UCX stages every GPU buffer through host memory with `cuda_copy`, and that path falls to 0.26-0.84 GiB/s in both directions, which is one to two orders of magnitude below the DRAM WRITE path on the same link. This, rather than the network, is why NIXL is slower than NCCL for GPU tensors: NCCL performs its own staging with a dedicated proxy thread, pre-registered bounce buffers, and many parallel channels, and reaches 11.5 GiB/s GPU-to-GPU between the same two nodes.

For reference, each test node provides about 380 Gbps across its two eRDMA interfaces, or roughly 22 GiB/s per interface. The 20.4 GiB/s DRAM WRITE result is therefore close to the per-device ceiling, and NCCL's 11.5 GiB/s is about half of it. The `100 Gb/sec (4X EDR)` value that `/sys/class/infiniband/erdma_0/ports/1/rate` reports is a nominal InfiniBand encoding, not the real limit.

> **Note:** NIXL reports a WRITE as `DONE` once the local side is drained, so a per-operation timing can exceed the wire rate. The WRITE figures above are bracketed by a NIXL notification, which the target receives only after the data arrives. A plain TCP round trip proves nothing, because the socket isn't ordered against the RDMA path.

## Run NIXL through Ray Direct Transport

[`rdt_nixl_vs_nccl.py`](rdt_nixl_vs_nccl.py) deploys two GPU actors on different nodes and moves a 256 MiB CUDA tensor through RDT, comparing all three backends. The following results are steady-state transfers of 256 MiB, GPU-to-GPU:

| Transport | iter 1 | iter 2 | Status |
|---|---|---|---|
| `tensor_transport="nixl"` (UCX backend) | 4.5 GiB/s | **6.2 GiB/s** | Works |
| `tensor_transport="nixl"` (Mooncake backend) | — | — | Segmentation fault |
| `tensor_transport="nccl"` (GPUDirect RDMA) | 10.5 GiB/s | **11.0 GiB/s** | Works |

The NIXL with Mooncake failure is a Ray limitation. Line 215 of `nixl_tensor_transport.py` in Ray 2.57 hard-codes the backend selection as `return "LIBFABRIC" if _is_efa_available() else "UCX"`, which supports only UCX and LIBFABRIC (AWS Elastic Fabric Adapter). There's no branch for Mooncake. Even if you remove the UCX plugin, Ray still tries to register GPU memory with `backend=UCX`, and the layer below fails with `no available backends for mem type 'VRAM_SEG'`. This isn't a Mooncake or eRDMA problem: outside Ray, the `nixl_check.py` and `nixl_tuning_sweep.py` scripts in this directory reach 19 GiB/s for GPU WRITE and 12 GiB/s for GPU READ with the Mooncake backend alone.

For the NIXL with UCX path that does work end to end in Ray, 6.2 GiB/s against NCCL's 11.0 GiB/s puts NIXL at about 56% of NCCL's speed. The bottleneck is the `get_zcopy` implementation of UCX, which allows only one RDMA READ in flight at a time (see [What limits throughput](#what-limits-throughput)), while the hardware sustains four times that rate (`ib_read_bw -q 4` returns 215 Gb/s). A UCX release that pipelines multiple outstanding READs would narrow this gap.

## Limitations

- NCCL with GPUDirect RDMA remains the highest-throughput option for GPU tensors in Ray: 11 GiB/s, against 6.2 GiB/s for NIXL with UCX. Use NIXL only when your stack requires it, for example for prefill and decode (PD) disaggregation in vLLM.
- NIXL with Mooncake doesn't work inside Ray, because of the hard-coded backend selection described above. Outside Ray it delivers the highest measured throughput, 19 GiB/s for GPU WRITE. If you need Mooncake inside Ray, build NIXL with only the Mooncake plugin, by removing `libplugin_UCX.so` from the plugin directory, and patch the backend selection in Ray.
- The GPU measurements require GPUDirect RDMA. Without it, VRAM paths fall below 1 GiB/s. This happens, for example, when the `erdma` module is rebuilt against the in-tree `ib_core` and loses `ib_umem_get_peer`. The nodes must run the original OFED RDMA stack with `nvidia_peermem` loaded.
- Both approaches require a patched UCX or a source-built Mooncake, so they're practical only when you build a custom image, which is what [`Dockerfile`](Dockerfile) and [`build-job.yaml`](build-job.yaml) provide.

## What's next

- [Ray Direct Transport (RDT) on eRDMA](README.md): run RDT with the NCCL backend, which is the faster option on eRDMA.
- [Set up a basic RayCluster](../../../1-user-guide/1-set-up-a-basic-raycluster/README.md): deploy and use a RayCluster when you don't need RDMA transfers.
