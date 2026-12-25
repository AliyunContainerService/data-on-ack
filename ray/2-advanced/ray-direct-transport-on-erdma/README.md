# Ray Direct Transport (RDT) on eRDMA

Ray Direct Transport (RDT), introduced in Ray 2.57, moves GPU tensors directly between actors and bypasses the Ray object store. In the standard path, Ray copies a tensor from GPU memory to host memory, serializes it into the object store, and deserializes it on the receiver. With RDT, the tensor stays in GPU memory and travels point-to-point over a high-performance transport: NCCL, GLOO, or NIXL.

Elastic RDMA (eRDMA) is Alibaba Cloud's elastic RDMA network, available on ordinary Elastic Compute Service (ECS) instances. With eRDMA, a standard Container Service for Kubernetes (ACK) GPU node pool gets RDMA-speed GPU-to-GPU transfers across nodes, without a dedicated InfiniBand cluster.

In this guide, you:

1. Build a Ray image that contains the eRDMA userspace libraries, using a BuildKit daemon that runs in the cluster.
2. Deploy a RayCluster whose GPU workers request `aliyun/erdma` devices.
3. Run an RDT demo that moves a 512 MiB GPU tensor between two nodes, and confirm that the traffic used the RDMA path.

The commands and results in this guide were measured on ACK 1.36 with KubeRay 1.5.1 and Ray 2.57.0, on two GPU nodes that provide eRDMA.

> **Note:** Set `tensor_transport="nccl"` on eRDMA. The NIXL transport doesn't work with the prebuilt packages: the Unified Communication X (UCX) backend of NIXL needs unreliable datagram (UD) queue pairs to establish its reliable connection (RC) queue pairs, and eRDMA doesn't implement UD (`uct_iface_open(ud_verbs/erdma_0:1) failed: Address not valid`). For the workarounds and the measured cost of each option, see [Transport options](#transport-options).

## Prerequisites

- An [ACK managed cluster](https://help.aliyun.com/zh/ack/ack-managed-and-ack-dedicated/user-guide/create-an-ack-managed-cluster-2).
- The [KubeRay Operator](https://help.aliyun.com/zh/ack/cloud-native-ai-suite/use-cases/ack-install-kuberay-components) component installed in the cluster.
- A GPU node pool that supports eRDMA, with the [eRDMA interface enabled](https://help.aliyun.com/zh/ecs/user-guide/configure-erdma-on-an-enterprise-level-instance).
- The `ack-erdma-controller` component installed, so that nodes publish the `aliyun/erdma` extended resource.
- A container image repository that you can push to, and a `kubernetes.io/dockerconfigjson` Secret for that repository in the cluster.

Confirm that at least two GPU nodes report both GPU and eRDMA capacity:

```bash
kubectl get nodes -o custom-columns='NAME:.metadata.name,GPU:.status.capacity.nvidia\.com/gpu,ERDMA:.status.capacity.aliyun/erdma'
```

The following output is an example:

```
NAME                   GPU   ERDMA
cn-beijing.10.0.5.75   8     400
cn-beijing.10.0.5.76   8     400
```

If the `ERDMA` column is empty on a node, check the `alibabacloud-erdma-agent` pod on that node. A common cause is that the `erdma` kernel module fails to load after a kernel upgrade.

### Check the memlock limit

RDMA queue pairs are backed by pinned memory, so containers need an unlimited `RLIMIT_MEMLOCK`. Kubernetes provides no per-pod setting for this limit: a container inherits it from containerd. If containerd runs with the systemd default of 64 KiB, every `ibv_create_qp` call inside a pod fails with `ENOMEM`, and NCCL reports the following error:

```
NCCL WARN Call to ibv_create_qp failed with error Unknown error -12
```

Check the limit on each node that runs a Ray worker:

```bash
systemctl show containerd -p LimitMEMLOCK
```

If the output isn't `infinity`, raise the limit and restart containerd. Restarting containerd doesn't stop running containers, but containers that start afterwards use the new limit:

```bash
mkdir -p /etc/systemd/system/containerd.service.d
printf '[Service]\nLimitMEMLOCK=infinity\n' > /etc/systemd/system/containerd.service.d/10-memlock.conf
systemctl daemon-reload
systemctl restart containerd
```

After the change, `ulimit -l` inside a Ray worker pod returns `unlimited`.

## Build an image with eRDMA userspace libraries

The `rayproject/ray-llm` image doesn't include the `erdma` provider for `libibverbs`, so no process in the container can detect the eRDMA device. The [`Dockerfile`](Dockerfile) in this directory starts from the Ray 2.57.0 base image, installs the eRDMA userspace packages (`libibverbs1`, `ibverbs-providers`, `ibverbs-utils`, and `librdmacm1`) from the Alibaba Cloud eRDMA APT repository, and installs a NCCL version that works on eRDMA.

Build the image inside the cluster with BuildKit, for two reasons: the eRDMA APT repository (`mirrors.cloud.aliyuncs.com`) is reachable only from inside a VPC, and pulling and pushing a multi-gigabyte Ray image is much faster from an ECS instance than from a local machine.

> **Note:** This guide refers to the base image as `rayproject/ray-llm:2.57.0-py312-cu130`. Where `docker.io` isn't reachable, such as regions in mainland China, replace it with a mirrored copy of the same image that your nodes can pull. The mirror used for this testing is pull-only, so push the image that you build to a repository that you own. Replace the repository and Secret names in every command with your own.

> **Caution:** NCCL 2.28.9, which is bundled with PyTorch 2.11, segfaults inside `ncclNetInit()` as soon as it probes an eRDMA device. NCCL 2.28.7 fails the same way. NCCL 2.28.3, 2.29.7, and 2.30.7 work, so the Dockerfile installs `nvidia-nccl-cu13==2.30.7`. Without this step, every NCCL job on eRDMA exits with `SIGSEGV ... ncclNetInit()`.

### Deploy BuildKit

[`buildkitd.yaml`](buildkitd.yaml) deploys a `buildkitd` daemon as a Deployment and a Service, backed by a 200 GiB disk for the build cache. Unpacking the Ray base image requires more than 100 GiB; without the extra disk, the pod is evicted for exhausting the node's ephemeral storage. The same file deploys a `buildkit-client` pod that has `buildctl` and your registry credentials mounted:

```bash
kubectl apply -f buildkitd.yaml
kubectl wait --for=condition=Ready pod -l app=buildkitd --timeout=600s
kubectl wait --for=condition=Ready pod/buildkit-client --timeout=600s
```

The client pod needs credentials for both registries: it pulls from the base image repository and pushes to yours. If the two repositories need different credentials, merge the two Docker configuration files into one Secret:

```bash
kubectl get secret <your-pull-secret> -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d > /tmp/a.json
kubectl get secret <your-push-secret> -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d > /tmp/b.json
jq -s '{auths: (.[0].auths + .[1].auths)}' /tmp/a.json /tmp/b.json > /tmp/merged.json
kubectl create secret generic buildkit-push-creds --from-file=config.json=/tmp/merged.json
```

### Build and push the image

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

The following output is abbreviated. The first build takes about 20 minutes, most of which is pulling and pushing about 11 GiB of layers:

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

If the push fails with `insufficient_scope: authorization failed`, your credentials allow pulling only. Push to a repository that you own.

## Deploy the RayCluster

[`ray-cluster-erdma.yaml`](ray-cluster-erdma.yaml) creates a RayCluster with a CPU-only head and two GPU workers. The following settings differ from a basic RayCluster and are what eRDMA requires:

- Workers request `aliyun/erdma: 1` in addition to `nvidia.com/gpu: 1`.
- Workers set `hostNetwork: true`, `hostIPC: true`, and `dnsPolicy: ClusterFirstWithHostNet`, and add the `IPC_LOCK` capability so that `libibverbs` can pin memory.
- Environment variables point NCCL at the eRDMA device: `NCCL_IB_DISABLE=0`, `NCCL_IB_HCA=erdma_0`, and `NCCL_SOCKET_IFNAME=eth0`.
- The head sets `num-cpus: "0"` and `num-gpus: "0"`. The head container has no GPU limit, so it can see all GPUs of the node it is scheduled on. If the head advertises those GPUs to Ray, Ray can schedule a GPU actor onto a pod that has no eRDMA device.
- `nodeSelector` targets the eRDMA-capable GPU nodes. Change the labels in the selector to match your node pool.

```bash
kubectl apply -f ray-cluster-erdma.yaml
kubectl get pods -l ray.io/cluster=ray-erdma-cluster -o wide
```

The following output is an example:

```
NAME                                       READY   STATUS    RESTARTS   AGE   IP          NODE
ray-erdma-cluster-gpu-erdma-worker-nldp2   1/1     Running   0          2m1s  10.0.5.76   cn-beijing.10.0.5.76
ray-erdma-cluster-gpu-erdma-worker-zttzj   1/1     Running   0          2m1s  10.0.5.75   cn-beijing.10.0.5.75
ray-erdma-cluster-head-9v5sd               1/1     Running   0          2m1s  10.0.5.82   cn-beijing.10.0.5.76
```

### Verify eRDMA in the worker pods

```bash
WORKER=$(kubectl get pod -l ray.io/cluster=ray-erdma-cluster,ray.io/node-type=worker -o jsonpath='{.items[0].metadata.name}')
kubectl exec $WORKER -c ray-worker -- bash -lc 'ulimit -l; ibv_devinfo -d erdma_0 | head -12'
```

The output confirms an unlimited memlock and an active eRDMA port:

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

Also confirm that the image contains the pinned NCCL version:

```bash
kubectl exec $WORKER -c ray-worker -- bash -lc 'python -c "import torch, cupy.cuda.nccl as n; print(n.get_version())"'
# 23007
```

## Run the RDT demo

[`rdt_nccl_demo.py`](rdt_nccl_demo.py) creates a `Producer` actor and a `Consumer` actor, and a `STRICT_SPREAD` placement group forces them onto different nodes. The producer method is annotated with `@ray.method(tensor_transport="nccl")` and returns a 512 MiB CUDA tensor. Ray transfers that tensor GPU-to-GPU with NCCL over eRDMA, instead of routing it through the object store:

```python
@ray.remote(num_gpus=1)
class Producer:
    @ray.method(tensor_transport="nccl")
    def make_tensor(self, n: int):
        return torch.ones(n, dtype=torch.float32, device="cuda")


# The receiving actor needs enable_tensor_transport=True as well.
@ray.remote(num_gpus=1, enable_tensor_transport=True)
class Consumer:
    def consume(self, tensor: torch.Tensor):
        ...


create_collective_group([producer, consumer], backend="nccl")
```

The following two requirements are easy to miss:

- The receiving actor needs `enable_tensor_transport=True`. Only actors that declare a tensor transport get the background thread that services RDT receives. Without that thread, the receive is queued behind `consume()`, which is itself blocked waiting for the tensor, and the transfer fails with `ObjectRef ... not found in RDT object store after 60.0s`.
- The NCCL transport needs an explicit collective group over the participating actors, created with `ray.experimental.collective.create_collective_group`.

Run the demo from the head pod:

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

The first iteration includes the time to set up the NCCL communicator. In steady state, 512 MiB crosses the network in about 42 ms, which is about 11.8 GiB/s. This rate isn't the ceiling: each test node provides about 380 Gbps across its two eRDMA interfaces, and a write-based transfer measured on a single interface reaches 20.4 GiB/s (see [`nixl/`](nixl/)). A single-interface NCCL path without GPUDirect RDMA therefore uses roughly half the bandwidth of one interface.

### Confirm that traffic used eRDMA

If the RDMA path is unusable, NCCL falls back to TCP without reporting an error, so check the device counters. On the node that runs the producer, read the counter before and after a run:

```bash
kubectl exec $WORKER -c ray-worker -- cat /sys/class/infiniband/erdma_0/ports/1/hw_counters/hw_tx_bytes_cnt
```

Three 512 MiB transfers move 1.53 GiB through the device:

```
eRDMA tx during RDT run: 1.53 GiB
```

As a control, run the demo again with `NCCL_IB_DISABLE=1`, which forces NCCL onto sockets. The job still succeeds, but the eRDMA counter doesn't change:

```
TCP-run eRDMA tx delta: 0.000 GiB
```

The NCCL log inside the worker is another place to check. The demo sets `NCCL_DEBUG=INFO`, which writes `/tmp/nccl-*.log`:

```
NET/IB : Using [0]erdma_0:1/RoCE [RO]; OOB eth0:10.0.5.76<0>
NET/IB: ncclIbReceiverQpsCreateToRts: QP created: port=1 dev=0 devName=erdma_0 ...
```

To tell "eRDMA or NCCL is broken" apart from "Ray RDT is misconfigured", run NCCL without Ray: [`erdma-nccl-check-pods.yaml`](erdma-nccl-check-pods.yaml) starts one plain pod on each eRDMA node, and [`nccl_allreduce_check.py`](nccl_allreduce_check.py) runs a two-rank `all_reduce` between them. For usage, see the docstring of the script. On the tested setup, a 0.5 GiB `all_reduce` takes 80–90 ms over eRDMA. With `NCCL_IB_DISABLE=1` the wall time is similar, but the device counter stays flat, which is how you tell the two paths apart.

## Transport options

RDT supports the following transports on eRDMA:

- **NCCL:** the recommended transport. It reaches about 11.5 GiB/s GPU-to-GPU.
- **NIXL:** not supported by the prebuilt wheels. The wheels bundle their own UCX and their own renamed copy of `libibverbs`, so UCX detects no RDMA device at all. After you redirect the wheel to the system `libibverbs`, the `rc_verbs` transport of UCX still creates a shared receive queue (SRQ), which eRDMA doesn't implement (`ibv_create_srq() failed: Operation not supported`). You can still make NIXL work, either by rebuilding UCX with Alibaba Cloud's eRDMA patch or by building NIXL from source with the Mooncake backend. Both methods and their measurements are documented in [`nixl/`](nixl/). GPU-to-GPU throughput is about 0.84 GiB/s with NIXL over UCX, compared with about 11.5 GiB/s with NCCL, so use NIXL only when your stack requires it.
- **GLOO:** supported, but it is a CPU transport. It copies tensors to host memory first, which removes the benefit of RDT for GPU tensors.

## Limitations

- **Object mutability:** unlike a regular Ray object, a tensor that you pass through RDT isn't copied. The producer and the consumer can reference the same GPU memory, so don't modify a tensor after you return it. For more information, see [RDT object mutability](https://docs.ray.io/en/latest/ray-core/direct-transport/direct-transport.html#object-mutability).
- **Object store fallback:** calling `ray.get` on an RDT object reference from the driver or from a non-GPU process falls back to the object store and copies the data. Keep the hot path actor-to-actor.
- **No GPUDirect RDMA:** the tested nodes report `NET/IB : GPU Direct RDMA Disabled for HCA 0 'erdma_0'`, so data still passes through host memory. The overhead is small here because the Peripheral Component Interconnect Express (PCIe) bandwidth far exceeds the network interface bandwidth and NCCL overlaps the staging copies with the transfers. If the staging path isn't optimized, throughput falls below 1 GiB/s, which is the case for NIXL over UCX (see [`nixl/`](nixl/)).
- **One worker pod per node:** `hostNetwork: true` limits each node to one Ray worker pod, so set `replicas` to your node count.
- **One collective group per transport:** an actor can join only one collective group per backend at a time. Ray destroys a group when a transfer fails, so a failed run can leave `NCCLUniqueIDStore` actors behind. Remove them before you retry.

## Clean up

Delete the RayCluster and the BuildKit workloads:

```bash
kubectl delete -f ray-cluster-erdma.yaml
kubectl delete -f buildkitd.yaml
```

## What's next

- [NIXL on eRDMA](nixl/README.md): make the NIXL transport work on eRDMA, and see which component limits GPU throughput on that path.
- [Set up a basic RayCluster](../../1-user-guide/1-set-up-a-basic-raycluster/README.md): deploy and use a RayCluster when you don't need RDMA transfers.

