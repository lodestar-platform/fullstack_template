// A link preview card for each page, 1200 x 630, drawn from its title and description after the build, by the
// Chromium the checks install. Nothing is committed: dist/og/ holds the cards, and each page's head names its own.
import { mkdir, readdir, readFile, writeFile } from 'node:fs/promises';
import { dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

import { STAR } from './star.mjs';

const card = ({ name, label, mark }, fonts, title, words) =>
  `<style>@font-face{font-family:H;font-weight:300 900;src:${fonts.head}}@font-face{font-family:T;font-weight:300 700;src:${fonts.text}}*{box-sizing:border-box;margin:0}body{width:1200px;height:630px;background:#0b1530;color:#eef2fb;padding:64px 72px;display:grid;grid-template-rows:auto 1fr;font-family:T}.b{display:flex;align-items:center;gap:20px;font:700 38px H}.b svg{width:72px}.b span{font:400 30px T;color:#b3bfda;border-left:2px solid #34436d;padding-left:20px}main{align-self:end;border-top:8px solid #f2b84b;padding-top:34px}h1{font:800 ${title.length > 34 ? 68 : 84}px/1.06 H;letter-spacing:-.02em;text-wrap:balance}p{font-size:32px;line-height:1.4;color:#b3bfda;margin-top:20px;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}</style><div class="b">${mark ? STAR : ''}${name}${label ? `<span>${label}</span>` : ''}</div><main><h1>${title}</h1><p>${words}</p></main>`;

export default function cards(options) {
  const brand = { name: options.name, label: options.sites.find((s) => s.current)?.label, mark: options.mark ?? true };
  let site;
  return {
    name: 'look-cards',
    hooks: {
      'astro:config:done': ({ config }) => {
        site = new URL(config.base.replace(/\/?$/, '/'), config.site);
      },
      'astro:build:done': async ({ dir }) => {
        const font = async (file) => `url(data:font/woff2;base64,${await readFile(new URL(`./fonts/${file}`, import.meta.url), 'base64')})`;
        const fonts = { head: await font('rhd.woff2'), text: await font('rht.woff2') };
        const { chromium } = await import('playwright');
        const browser = await chromium.launch();
        try {
          const tab = await browser.newPage({ viewport: { width: 1200, height: 630 } });
          for (const file of (await readdir(dir, { recursive: true })).filter((f) => f.endsWith('.html'))) {
            const html = await readFile(new URL(file, dir), 'utf8');
            // the values are already escaped as HTML; a redirect page has neither
            const meta = (name) => html.match(new RegExp(`<meta (?:property|name)="${name}" content="([^"]*)"`))?.[1];
            const title = meta('og:title');
            if (!title) continue;
            const image = `og/${file.replace(/\/?index\.html$|\.html$/, '') || 'index'}.png`;
            // a checkout path may hold spaces: a URL's pathname would keep them as %20
            const path = fileURLToPath(new URL(image, dir));
            await mkdir(dirname(path), { recursive: true });
            await tab.setContent(card(brand, fonts, title, meta('description') ?? ''));
            await tab.evaluate(() => document.fonts.ready);
            await tab.screenshot({ path });
            const url = new URL(image, site).href;
            const tags = [
              ['property="og:image"', url],
              ['property="og:image:width"', 1200],
              ['property="og:image:height"', 630],
              ['property="og:image:alt"', title],
              ['name="twitter:image"', url],
            ].map(([key, value]) => `<meta ${key} content="${value}">`);
            await writeFile(new URL(file, dir), html.replace('</head>', () => `${tags.join('')}</head>`));
          }
        } finally {
          await browser.close();
        }
      },
    },
  };
}
