import Link from '@docusaurus/Link';
import useBaseUrl from '@docusaurus/useBaseUrl';
import CopyButton from './CopyButton';
import styles from '../pages/index.module.css';

const installCommand = `git clone https://github.com/AliyunContainerService/data-on-ack.git
helm install ack-ai-dashboard data-on-ack/charts/ack-ai-dashboard -n kube-ai --create-namespace \\
  --set 'admin-ui.dashboard.ingress.hosts[0].host=<YOUR_DASHBOARD_DOMAIN>' \\
  --set 'grafana.adminPassword=<YOUR_GRAFANA_PASSWORD>'`;

export default function Hero() {
  const aliyunLogo = useBaseUrl('/img/brand/aliyun-logo-cn.png');

  return (
    <section className={styles.hero}>
      <div className={styles.aurora} aria-hidden="true" />
      <div className={styles.heroGrid} aria-hidden="true" />
      <div className={styles.heroInner}>
        <div className={styles.eyebrowRow}>
          <span className={styles.brandPill}>
            <img src={aliyunLogo} alt="阿里云" width="82" height="19" />
            容器服务 ACK 出品
          </span>
          <span className={styles.openPill}>Open Source · Apache-2.0</span>
        </div>

        <p className={styles.kicker}>DATA / AI ON ACK</p>
        <h1 className={styles.heroTitle}>
          可<span className={styles.heroAccent}>自由定制</span>的<br />云原生<span className={styles.heroLatin}>AI</span>与数据平台
        </h1>
        <p className={styles.heroLead}>
          以ACK为底座的AI与数据平台：<br />开源开放、按需组合原子能力、定制适合你自身业务的平台化能力
        </p>

        <div className={styles.actions}>
          <Link className={styles.primaryButton} to="/docs/ai-console/operations-console/deploy">
            五分钟快速部署 <span aria-hidden="true">→</span>
          </Link>
          <a
            className={styles.secondaryButton}
            href="https://github.com/AliyunContainerService/data-on-ack"
            target="_blank"
            rel="noreferrer">
            GitHub ↗
          </a>
        </div>

        <div className={styles.terminal} aria-label="Helm 快速安装命令">
          <div className={styles.terminalBar}>
            <span className={styles.terminalDots} aria-hidden="true">● ● ●</span>
            <span>ai-dashboard — helm</span>
            <CopyButton text={installCommand} label="复制 Helm 安装命令" />
          </div>
          <pre>
            <code>
              <span className={styles.comment}># 部署运维控制台（访问域名与 Grafana 密码为必填项）</span>{'\n'}
              <span className={styles.prompt}>$</span> git clone https://github.com/AliyunContainerService/data-on-ack.git{'\n'}
              <span className={styles.prompt}>$</span> helm install ack-ai-dashboard data-on-ack/charts/ack-ai-dashboard -n kube-ai --create-namespace \{'\n'}
              {'  '}--set 'admin-ui.dashboard.ingress.hosts[0].host=&lt;YOUR_DASHBOARD_DOMAIN&gt;' \{'\n'}
              {'  '}--set 'grafana.adminPassword=&lt;YOUR_GRAFANA_PASSWORD&gt;'
            </code>
          </pre>
          <p className={styles.terminalHelp}>
            开发控制台需单独安装。<Link to="/docs/ai-console/operations-console/deploy">查看完整部署参数 →</Link>
          </p>
        </div>

        <dl className={styles.stats}>
          <div><dt>2</dt><dd>双控制台协同</dd></div>
          <div><dt>4</dt><dd>核心开源组件</dd></div>
          <div><dt>13+</dt><dd>篇实战文档</dd></div>
          <div><dt>Apache-2.0</dt><dd>完全开源</dd></div>
        </dl>
      </div>
    </section>
  );
}
