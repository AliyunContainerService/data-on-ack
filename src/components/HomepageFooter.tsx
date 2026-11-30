import Link from '@docusaurus/Link';
import styles from '../pages/index.module.css';

export default function HomepageFooter() {
  return (
    <footer className={styles.ctaBand}>
      <div className={styles.ctaGlow} aria-hidden="true" />
      <div className={styles.ctaInner}>
        <p className={styles.sectionEyebrow}>SHIP YOUR AI PLATFORM</p>
        <h2>准备好把 AI 平台部署到 Kubernetes 了吗？</h2>
        <p>两条 Helm 命令，五分钟拥有企业级云原生 AI 平台。</p>
        <div className={styles.actions}>
          <Link className={styles.primaryButton} to="/docs/ai-suite">进入 AI 套件文档 →</Link>
          <a className={styles.darkButton} href="https://github.com/AliyunContainerService/data-on-ack">Star 我们 ↗</a>
        </div>
      </div>
    </footer>
  );
}
