# RL on ACK

Guides for running agentic **Reinforcement Learning (RL)** post-training on Alibaba Cloud Container
Service for Kubernetes (ACK): dataset preparation, launching an RL job, and a rollout control plane
for trajectory management. Examples use the **slime + harbor** stack (see
[0-related-repositories](1-user-guide/0-related-repositories/README.md)); a verl-based path is
covered in the run guide. Each guide ships an English `README.md` and a Chinese `README_ZH.md`.

## 1. User Guide (basics)

| # | Guide | What you learn |
|---|-------|----------------|
| 0 | [Related repositories](1-user-guide/0-related-repositories/README.md) | The three repos this stack builds on (slime / harbor / verl-recipe) and what Alibaba contributes upstream |
| 1 | [Prepare a dataset](1-user-guide/1-prepare-dataset/README.md) | ACR setup (aliyun CLI), build/push task sandbox images, pull secret, prompt manifest |
| 2 | [Run an RL task](1-user-guide/2-run-an-rl-task/README.md) | NAS + KubeRay + workspace image + RayCluster, then launch slime GRPO (or the verl recipe), monitor, read results |

## 2. Advanced

### RolloutServer

#### Deployment and trajectory management

| # | Guide | Problem it solves |
|---|-------|-------------------|
| 3 | [Manage trajectories with RolloutServer](2-advanced/3-rolloutserver-trajectory-management/README.md) | Deploy a rollout control plane: run trials with fault tolerance/quota, persist trajectories, serve RL training data |
| 3a | [Rollout Server configuration and use](2-advanced/3-rolloutserver-trajectory-management/USAGE.md) | ACK Helm, E2B or SandboxSet, concurrency, and archiving |
| 4 | [Post-process trajectories with Rollout Server and RayCluster](2-advanced/4-rolloutserver-ray-trajectory-postprocessing/README.md) | Connect completion callbacks to Ray Serve, analyze trajectories with Bailian, and persist analysis to OSS |
| 5 | [Run Rollout Server and sandboxes on ACS](2-advanced/5-rolloutserver-on-acs/README.md) | Helm configuration for deploying in an ACS cluster, borrowing ACS compute from ACK for sandboxes, and using ACS Agent Sandbox warm pools |

#### Scaling and operations

| # | Guide | Problem it solves |
|---|-------|-------------------|
| 6 | [Support tens of thousands of concurrent rollouts](2-advanced/6-rolloutserver-high-concurrency/README.md) | Scale RolloutServer to 10k–50k concurrent rollouts: architecture, deployment modes, quota/scheduler/storage tuning, sandbox capacity, verification |
| 7 | [Serve Evaluation and RL on one RolloutServer](2-advanced/7-rolloutserver-eval-rl/README.md) | Share one server between evaluation and RL: per-request model endpoints/credentials, provider Secret injection, Backend/Queue isolation |
| 8 | [Task management](2-advanced/8-rolloutserver-task-management/README.md) | Full job/run/trial lifecycle: submit, query, cancel, retry, dataset batches, Viewer queries, SDK usage and pitfalls |
| 9 | [Token management](2-advanced/9-rolloutserver-token-management/README.md) | API authentication: regular/admin tokens, Secret injection, smooth multi-token rotation, batch controller auth |

### Other topics

More advanced topics (image caching, P2P-accelerated environment setup) are planned.

## Prerequisites (shared)

- An [ACK managed cluster](https://help.aliyun.com/zh/ack/) with GPU nodes.
- A container registry (Alibaba Cloud ACR) reachable from the cluster.
- `kubectl`, Helm 3, Docker, and the `aliyun` CLI on your workstation.
