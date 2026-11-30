import Link from '@docusaurus/Link';
import useBaseUrl from '@docusaurus/useBaseUrl';
import {useState} from 'react';
import styles from '../pages/index.module.css';

const capabilities = [
  ['⌘', '交互式开发', 'Jupyter 与 VSCode Notebook 秒级创建，环境可复现。'],
  ['⇄', '分布式训练', 'Arena 与 Ray 支持多机多卡训练和优先级调度。'],
  ['↗', '模型推理服务', '模型一键部署，支持灰度发布与弹性伸缩。'],
  ['◫', '弹性配额', 'ElasticQuotaTree 让团队资源共享与隔离兼得。'],
  ['⌁', '成本洞察', '按团队和任务追踪 GPU 成本，让投入清晰可见。'],
  ['◇', '企业级治理', 'RAM 身份、用户组隔离、审计与备份恢复。'],
];

export default function PlatformSections() {
  const [architectureDetail, setArchitectureDetail] = useState('选择架构节点，查看该层的职责。');
  const dashboard = useBaseUrl('/img/docs/dashboard-overview.png');
  const devConsole = useBaseUrl('/img/docs/dev-console-overview.png');

  return (
    <>
      <section className={`${styles.section} ${styles.altSection}`} id="consoles">
        <header className={styles.sectionHead}>
          <p className={styles.sectionEyebrow}>Two Consoles, One Platform</p>
          <h2>一套平台，双重视角</h2>
          <p>管理员掌控集群治理，算法工程师专注模型迭代——各司其职，互不阻塞。</p>
        </header>
        <div className={styles.consoleGrid}>
          <article className={styles.consoleCard}>
            <div className={styles.browserBar}>● ● ● <span>ai-dashboard · 运维控制台</span></div>
            <img src={dashboard} alt="运维控制台总览" loading="lazy" />
            <div className={styles.consoleBody}>
              <h3><span>ADMIN</span> 运维控制台</h3>
              <p>用户与配额治理、GPU 资源全景、节点诊断与成本洞察，一屏尽览。</p>
              <Link to="/docs/ai-console/operations-console">查看功能指南 →</Link>
            </div>
          </article>
          <article className={styles.consoleCard}>
            <div className={styles.browserBar}>● ● ● <span>ai-dev-console · 开发控制台</span></div>
            <img src={devConsole} alt="开发控制台总览" loading="lazy" />
            <div className={styles.consoleBody}>
              <h3><span>DEV</span> 开发控制台</h3>
              <p>Notebook 秒级启动、训练任务编排、模型一键推理，专注实验本身。</p>
              <Link to="/docs/ai-console/development-console">查看功能指南 →</Link>
            </div>
          </article>
        </div>
      </section>

      <section className={styles.section} id="capabilities">
        <header className={styles.sectionHead}>
          <p className={styles.sectionEyebrow}>Capabilities</p>
          <h2>从开发到上线，全链路覆盖</h2>
        </header>
        <div className={styles.capabilityGrid}>
          {capabilities.map(([icon, title, description]) => (
            <article className={styles.capabilityCard} key={title}>
              <span>{icon}</span><h3>{title}</h3><p>{description}</p>
            </article>
          ))}
        </div>
      </section>

      <section className={`${styles.section} ${styles.altSection}`} id="architecture">
        <header className={styles.sectionHead}>
          <p className={styles.sectionEyebrow}>Architecture</p>
          <h2>架构，一目了然</h2>
          <p>所有组件以 Helm Chart 交付，运行在标准 Kubernetes 之上。</p>
        </header>
        <div className={styles.architecture}>
          <button className={styles.persona} type="button" onClick={() => setArchitectureDetail('数据科学家、算法工程师和管理员通过统一入口使用平台。')} onFocus={() => setArchitectureDetail('数据科学家、算法工程师和管理员通过统一入口使用平台。')} aria-describedby="architecture-detail">数据科学家 · 算法工程师 · 管理员</button>
          <div className={styles.connector}>↓</div>
          <button className={styles.ingress} type="button" onClick={() => setArchitectureDetail('Nginx Ingress 提供平台统一访问域名和流量入口。')} onFocus={() => setArchitectureDetail('Nginx Ingress 提供平台统一访问域名和流量入口。')} aria-describedby="architecture-detail">Nginx Ingress <small>统一入口</small></button>
          <div className={styles.connector}>↓</div>
          <div className={styles.consoleNodes}>
            <button type="button" onClick={() => setArchitectureDetail('运维控制台负责用户、配额、监控与成本治理。')} onFocus={() => setArchitectureDetail('运维控制台负责用户、配额、监控与成本治理。')} aria-describedby="architecture-detail"><b>ai-dashboard</b><small>用户 · 配额 · 监控 · 成本</small></button>
            <button type="button" onClick={() => setArchitectureDetail('开发控制台面向算法工程师，统一管理 Notebook、训练与推理。')} onFocus={() => setArchitectureDetail('开发控制台面向算法工程师，统一管理 Notebook、训练与推理。')} aria-describedby="architecture-detail"><b>ai-dev-console</b><small>Notebook · 训练 · 推理</small></button>
          </div>
          <div className={styles.foundationNodes}>
            {[
              ['notebook-controller', 'notebook-controller 负责 Notebook 工作负载的生命周期管理。'],
              ['commit-agent', 'commit-agent 在 Notebook 内同步和提交代码。'],
              ['ElasticQuota', 'ElasticQuota 在团队间提供弹性资源配额与隔离。'],
              ['Prometheus + Grafana', 'Prometheus 与 Grafana 提供指标采集和可视化。'],
            ].map(([label, description]) => <button type="button" key={label} onClick={() => setArchitectureDetail(description)} onFocus={() => setArchitectureDetail(description)} aria-describedby="architecture-detail">{label}</button>)}
          </div>
          <button className={styles.foundation} type="button" onClick={() => setArchitectureDetail('所有平台组件最终运行在 ACK Pro 与标准 Kubernetes 能力之上。')} onFocus={() => setArchitectureDetail('所有平台组件最终运行在 ACK Pro 与标准 Kubernetes 能力之上。')} aria-describedby="architecture-detail">Alibaba Cloud ACK Pro · Kubernetes</button>
          <p className={styles.topologyDetail} id="architecture-detail" aria-live="polite">{architectureDetail}</p>
        </div>
      </section>

      <section className={styles.section} id="docs">
        <header className={styles.sectionHead}>
          <p className={styles.sectionEyebrow}>Documentation</p>
          <h2>文档，即查即用</h2>
        </header>
        <div className={styles.docsGrid}>
          <Link to="/docs/ai-console/operations-console"><b>运维控制台</b><p>部署、认证、配额、节点、工作负载和监控。</p><span>阅读文档 →</span></Link>
          <Link to="/docs/ai-console/development-console"><b>开发控制台</b><p>Notebook、训练任务、推理服务和数据集。</p><span>阅读文档 →</span></Link>
          <Link to="/docs/notebook"><b>Notebook</b><p>安装 Controller，创建并访问开发环境。</p><span>阅读文档 →</span></Link>
        </div>
      </section>
    </>
  );
}
