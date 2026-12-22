import type {Config} from '@docusaurus/types';
import type * as Preset from '@docusaurus/preset-classic';

const config: Config = {
  title: 'Data/AI on ACK',
  tagline: '基于阿里云容器服务 ACK 的云原生 AI/ML 平台',
  favicon: 'img/brand/ack-logo.png',

  url: 'https://aliyuncontainerservice.github.io',
  baseUrl: '/data-on-ack/',
  organizationName: 'AliyunContainerService',
  projectName: 'data-on-ack',
  trailingSlash: false,
  onBrokenLinks: 'throw',
  onBrokenAnchors: 'throw',

  markdown: {
    mermaid: true,
  },

  themes: ['@docusaurus/theme-mermaid'],

  i18n: {
    defaultLocale: 'zh-Hans',
    locales: ['zh-Hans'],
  },

  presets: [
    [
      'classic',
      {
        docs: {
          sidebarPath: './sidebars.ts',
          routeBasePath: 'docs',
          exclude: ['superpowers/**'],
          editUrl:
            'https://github.com/AliyunContainerService/data-on-ack/edit/main/',
        },
        blog: false,
        theme: {
          customCss: './src/css/custom.css',
        },
      } satisfies Preset.Options,
    ],
  ],

  themeConfig: {
    image: 'img/docs/dashboard-overview.png',
    metadata: [
      {
        name: 'description',
        content:
          '基于阿里云容器服务 ACK 的开源云原生 AI/ML 平台，覆盖模型开发、训练、推理与运维。',
      },
    ],
    navbar: {
      title: 'Data/AI on ACK',
      logo: {
        alt: '阿里云容器服务 ACK',
        src: 'img/brand/ack-logo.png',
      },
      items: [
        {to: '/', label: '概览', position: 'left'},
        {to: '/docs/ai-console', label: 'AI 控制台', position: 'left'},
        {to: '/docs/notebook', label: 'Notebook 开发环境', position: 'left'},
        {to: '/docs/ray', label: 'Ray', position: 'left'},
        {to: '/docs/windows-gpu-vm', label: 'Windows GPU 虚拟机', position: 'left'},
        {
          href: 'https://github.com/AliyunContainerService/data-on-ack',
          label: 'GitHub',
          position: 'right',
        },
      ],
    },
    footer: {
      style: 'dark',
      links: [
        {
          title: '文档',
          items: [
            {label: 'AI 控制台', to: '/docs/ai-console'},
            {label: 'Notebook', to: '/docs/notebook'},
            {label: 'Ray', to: '/docs/ray'},
            {label: 'Windows GPU 虚拟机', to: '/docs/windows-gpu-vm'},
          ],
        },
        {
          title: '社区',
          items: [
            {
              label: 'GitHub',
              href: 'https://github.com/AliyunContainerService/data-on-ack',
            },
          ],
        },
      ],
      copyright: `Copyright © ${new Date().getFullYear()} Alibaba Cloud. Apache-2.0 licensed.`,
    },
    prism: {
      additionalLanguages: ['bash', 'docker', 'json', 'yaml'],
    },
  } satisfies Preset.ThemeConfig,
};

export default config;
