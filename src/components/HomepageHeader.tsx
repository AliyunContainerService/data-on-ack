import styles from '../pages/index.module.css';

const technologies = [
  'Kubernetes',
  '阿里云 ACK',
  'Ray',
  'Arena',
  'Fluid',
  'Jupyter',
  'Prometheus',
  'Grafana',
];

export default function HomepageHeader() {
  return (
    <section className={styles.techStrip} aria-label="技术生态">
      <div className={styles.techInner}>
        <span className={styles.techLabel}>构建于云原生基石之上</span>
        <ul className={styles.techList}>
          {technologies.map((technology) => (
            <li key={technology}>{technology}</li>
          ))}
        </ul>
      </div>
    </section>
  );
}
