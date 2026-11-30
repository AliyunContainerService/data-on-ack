import Link from '@docusaurus/Link';
import {useState} from 'react';
import CopyButton from './CopyButton';
import styles from '../pages/index.module.css';

const rayCommand = `kubectl apply -f ray-cluster.yaml
kubectl get pods
kubectl exec -it $HEAD_POD -- ray status`;

const guides = [
  ['01', '部署并使用基础 RayCluster', '/docs/ray/user-guide/set-up-a-basic-raycluster'],
  ['02', '运行基础 Ray Job', '/docs/ray/user-guide/run-a-basic-ray-job'],
  ['03', '使用 Ray Data 读取 OSS 数据', '/docs/ray/user-guide/ray-data-with-oss'],
  ['04', '部署基础 Ray Service', '/docs/ray/user-guide/deploy-a-basic-ray-service'],
];

const advanced = [
  ['05', 'GCS 容错与高可用', '/docs/ray/advanced/gcs-fault-tolerance-on-aliyun'],
  ['06', 'GPU 共享与弹性调度', '/docs/ray/advanced/gpu-sharing-with-cgpu'],
  ['07', 'Ray Direct Transport on eRDMA', '/docs/ray/advanced/ray-direct-transport-on-erdma'],
  ['08', 'Kubernetes RBAC 认证', '/docs/ray/advanced/access-ray-cluster-with-k8s-rbac-authentication'],
];

function GuideColumn({title, items}: {title: string; items: string[][]}) {
  return (
    <div className={styles.guideColumn}>
      <p className={styles.guideTitle}>{title}</p>
      {items.map(([number, label, to]) => (
        <Link className={styles.guideItem} to={to} key={to}>
          <em>{number}</em><span>{label}</span><b aria-hidden="true">↗</b>
        </Link>
      ))}
    </div>
  );
}

export default function RaySection() {
  const [detail, setDetail] = useState('选择拓扑节点，查看它在 Ray 工作流中的职责。');

  const topologyNode = (label: string, description: string, className?: string) => (
    <button
      className={className}
      type="button"
      onClick={() => setDetail(description)}
      onFocus={() => setDetail(description)}
      aria-describedby="ray-topology-detail">
      {label}
    </button>
  );

  return (
    <section className={styles.section} id="ray">
      <header className={styles.sectionHead}>
        <p className={styles.sectionEyebrow}>Ray on ACK · 生产实践</p>
        <h2>把 Ray 算力，稳稳跑在生产级 ACK 上</h2>
        <p>从第一个 RayCluster 到 eRDMA 高性能传输，每一步都有可直接复用的配置与命令。</p>
      </header>

      <div className={styles.rayFeature}>
        <div className={styles.clusterPanel}>
          <div className={styles.panelTitle}>
            <span>demo-ray-cluster · kube-ai</span>
            <span className={styles.status}><i /> Running</span>
          </div>
          <div className={styles.clusterFlow}>
            <button className={styles.clientNode} type="button" onClick={() => setDetail('kubectl 提交 RayCluster 自定义资源，由 KubeRay Operator 声明式创建集群。')} onFocus={() => setDetail('kubectl 提交 RayCluster 自定义资源，由 KubeRay Operator 声明式创建集群。')} aria-describedby="ray-topology-detail">kubectl<small>KubeRay 声明式创建</small></button>
            <span className={styles.flowArrow}>→</span>
            <div className={styles.clusterBox}>
              <button className={styles.headNode} type="button" onClick={() => setDetail('Head Pod 承载 GCS、调度入口与 Ray Dashboard。')} onFocus={() => setDetail('Head Pod 承载 GCS、调度入口与 Ray Dashboard。')} aria-describedby="ray-topology-detail">Head Pod<small>GCS · Dashboard</small></button>
              <div className={styles.workerRow}>
                <button type="button" onClick={() => setDetail('worker-0 使用 GPU 与 eRDMA 执行高吞吐分布式计算。')} onFocus={() => setDetail('worker-0 使用 GPU 与 eRDMA 执行高吞吐分布式计算。')} aria-describedby="ray-topology-detail">worker-0<small>8× GPU · eRDMA</small></button>
                <button type="button" onClick={() => setDetail('worker-1 展示弹性扩缩与 NIXL 加速的数据传输能力。')} onFocus={() => setDetail('worker-1 展示弹性扩缩与 NIXL 加速的数据传输能力。')} aria-describedby="ray-topology-detail">worker-1<small>弹性伸缩 · NIXL</small></button>
              </div>
            </div>
          </div>
          <div className={styles.clusterOutputs}>
            {topologyNode('Ray Job · 分布式训练', 'Ray Job 将批处理与分布式训练任务提交到集群。')}
            {topologyNode('RayService · 在线推理', 'RayService 管理 Ray Serve 在线推理服务和滚动升级。')}
            {topologyNode('Ray Data · OSS 数据', 'Ray Data 并行读取 OSS 数据，为训练和推理提供输入。')}
          </div>
          <p className={styles.topologyDetail} id="ray-topology-detail" aria-live="polite">{detail}</p>
          <div className={styles.rayTerminal}>
            <div><span>ray-cluster — kubectl</span><CopyButton text={rayCommand} label="复制 Ray 命令" /></div>
            <pre><code><span className={styles.prompt}>$</span> kubectl apply -f ray-cluster.yaml{'\n'}<span className={styles.prompt}>$</span> kubectl get pods{'\n'}<span className={styles.prompt}>$</span> kubectl exec -it $HEAD_POD -- ray status</code></pre>
          </div>
        </div>

        <div className={styles.rayPoints}>
          <article><b>GPU</b><div><h3>GPU 共享与弹性调度</h3><p>cGPU 与 ElasticQuota 配额，把每一块 GPU 用到极致。</p></div></article>
          <article><b>RDT</b><div><h3>eRDMA 高性能传输</h3><p>Ray Direct Transport 与 NIXL 告别 TCP 瓶颈。</p></div></article>
          <article><b>HA</b><div><h3>生产级容错与安全</h3><p>GCS 容错、RBAC 认证与对象溢出直面生产场景。</p></div></article>
          <Link className={styles.primaryButton} to="/docs/ray">进入 Ray 实践 →</Link>
        </div>
      </div>

      <div className={styles.guideGrid}>
        <GuideColumn title="用户指南 / GETTING STARTED" items={guides} />
        <GuideColumn title="高级实践 / ADVANCED" items={advanced} />
      </div>
    </section>
  );
}
