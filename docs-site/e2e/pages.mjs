// The pages of the built site (dist/), the 404 page included.
import { readdirSync } from 'node:fs';

import { base } from '../src/lib/repo.mjs';

export const DIST = new URL('../dist/', import.meta.url);
export const root = base.replace(/\/?$/, '/');
export const files = readdirSync(DIST, { recursive: true });
export const htmlFiles = files.filter((f) => f.endsWith('.html'));
export const pages = htmlFiles.map((f) => root + f.replace(/(^|\/)index\.html$/, '$1'));
