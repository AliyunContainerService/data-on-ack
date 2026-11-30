import Layout from '@theme/Layout';
import HomepageHeader from '../components/HomepageHeader';
import Hero from '../components/Hero';
import RaySection from '../components/RaySection';
import PlatformSections from '../components/PlatformSections';
import HomepageFooter from '../components/HomepageFooter';
import styles from './index.module.css';

export default function Home() {
  return (
    <Layout
      title="云原生 AI/ML 平台"
      description="基于阿里云容器服务 ACK 的开源云原生 AI/ML 平台"
      noFooter>
      <main className={styles.landingPage}>
        <HomepageHeader />
        <Hero />
        <RaySection />
        <PlatformSections />
        <HomepageFooter />
      </main>
    </Layout>
  );
}
