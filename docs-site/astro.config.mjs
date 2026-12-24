// The documentation site: Astro + Starlight, built to static HTML for GitHub Pages (ADR-0041).
import { unified } from '@astrojs/markdown-remark';
import starlight from '@astrojs/starlight';
import { defineConfig } from 'astro/config';
import rehypeMermaid from 'rehype-mermaid';
import starlightLinksValidator from 'starlight-links-validator';

import { remarkGithubAlerts } from './src/lib/github-alerts.mjs';
import { rehypeDiagramSize } from './src/lib/diagram-size.mjs';
import { rehypeMermaidThemes } from './src/lib/mermaid-themes.mjs';
import { base, branch, brandName, logo, own, remarkRepoLinks, repository, repoUrl, site, siteName } from './src/lib/repo.mjs';
import look from './src/look/index.mjs';

const root = base.replace(/\/?$/, '/');

export default defineConfig({
  site,
  base,
  // the pages cannot read src/lib/repo.mjs themselves: what they need of it is set here (src/components/OwnLogo.astro)
  vite: { define: { 'import.meta.env.OWN_LOGO': JSON.stringify(logo ?? '') } },
  markdown: {
    // Astro 7 defaults to the satteri processor; these remark and rehype plugins need unified, hence the direct pin of @astrojs/markdown-remark.
    processor: unified({
      // Before Starlight's own plugins, which it appends: a GitHub alert becomes the directive its asides read.
      remarkPlugins: [remarkRepoLinks, remarkGithubAlerts],
      // Build-time diagrams: inline SVG, no diagram JavaScript in the pages. A diagram that fails to render fails the build.
      rehypePlugins: [rehypeMermaidThemes, [rehypeMermaid, { strategy: 'inline-svg', css: new URL('./src/look/diagram-fonts.css', import.meta.url) }], rehypeDiagramSize],
    }),
  },
  integrations: [
    starlight({
      title: siteName,
      description: 'A FastAPI and Next.js fullstack template: architecture, pipeline, design and practices.',
      social: [{ icon: 'github', label: 'GitHub', href: repoUrl }],
      editLink: { baseUrl: `${repoUrl}/edit/${branch}/docs-site/` },
      customCss: ['./src/styles/custom.css'],
      // The loaded repository files (LOADED) live outside src/content/docs; Starlight's asides and heading links
      // apply to them too.
      markdown: { processedDirs: ['..'] },
      sidebar: [
        {
          label: 'Start here',
          items: [
            { label: 'Getting started', slug: 'getting-started' },
            { label: 'Choosing a frontend', slug: 'frontend-choice' },
            { label: 'Architecture', slug: 'architecture' },
          ],
        },
        {
          label: 'Set up the platform',
          items: [
            { label: 'Platform setup', slug: 'setup/platform' },
            { label: 'GKE cluster', slug: 'setup/gke' },
            { label: 'Cloudflare', slug: 'setup/cloudflare' },
            { label: 'GitHub Pages', slug: 'setup/github-pages' },
            { label: 'AI reviewer (PR-Agent)', slug: 'setup/pr-agent' },
          ],
        },
        {
          label: 'Ship a change',
          items: [
            { label: 'The CI/CD pipeline', slug: 'pipeline' },
            { label: 'Releasing', slug: 'releasing' },
            { label: 'Security and supply chain', slug: 'security' },
          ],
        },
        {
          label: 'Why it is built this way',
          items: [
            { label: 'Design and decisions', slug: 'design' },
            { label: 'Practices adopted', slug: 'practices' },
          ],
        },
        {
          label: 'Contribute',
          items: [
            { label: 'Contributing', slug: 'contribute/contributing' },
          ],
        },
        {
          label: 'When something breaks',
          items: [
            { label: 'Troubleshooting', link: `${repoUrl}/blob/${branch}/wiki/troubleshooting.md` },
            { label: 'Operations runbook', link: `${repoUrl}/blob/${branch}/wiki/operations-runbook.md` },
            { label: 'Disaster recovery', link: `${repoUrl}/blob/${branch}/wiki/disaster-recovery.md` },
          ],
        },
        // The site is a reading path; the wiki is the complete reference, one click from every page.
        { label: 'Reference', items: [{ label: 'The wiki, in full', link: `${repoUrl}/blob/${branch}/wiki/README.md` }] },
      ],
      // Internal links and their #anchors; a broken one fails the build.
      plugins: [
        starlightLinksValidator(),
        // The shared look (src/look/), with the link preview card of each page.
        look(
          own
            ? {
                name: brandName,
                home: root,
                sites: [
                  { label: 'Platform', href: '/', current: false },
                  { label: 'Fullstack template', href: root, current: true },
                ],
                links: [
                  { label: 'Platform', href: '/' },
                  { label: 'Fullstack template', href: root },
                  { label: 'GitHub', href: `https://github.com/${repository.split('/')[0]}` },
                  { label: 'Report a problem', href: `${repoUrl}/issues` },
                  { label: 'Licence: Apache-2.0', href: `${repoUrl}/blob/${branch}/LICENSE` },
                ],
              }
            : {
                name: siteName,
                mark: false,
                home: root,
                sites: [],
                links: [
                  { label: 'GitHub', href: repoUrl },
                  { label: 'Report a problem', href: `${repoUrl}/issues` },
                ],
              },
        ),
      ],
      disable404Route: true,
    }),
  ],
});
