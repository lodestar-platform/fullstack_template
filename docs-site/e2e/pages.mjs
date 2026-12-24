// The pages of the built site, from its sitemap.
import { readdirSync, readFileSync } from 'node:fs';

import { base } from '../src/lib/repo.mjs';

export const DIST = new URL('../dist/', import.meta.url);
export const root = base.replace(/\/?$/, '/');
export const files = readdirSync(DIST, { recursive: true });
export const htmlFiles = files.filter((f) => f.endsWith('.html'));
const sitemap = readFileSync(new URL('sitemap-0.xml', DIST), 'utf8');
export const pages = [...sitemap.matchAll(/<loc>([^<]+)<\/loc>/g)].map((m) => new URL(m[1]).pathname);
// the sitemap leaves the 404 page out
export const all = [...pages, `${root}404.html`];
