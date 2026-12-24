// The shared look (src/look/) is the same folder in the platform's documentation site: src/look.sha256 is what both compare.
// Rules for this site only go into src/styles/custom.css.
// After a change: (cd src/look && find . -type f | LC_ALL=C sort | sed 's|^\./||' | xargs sha256sum) > src/look.sha256
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readdir, readFile } from 'node:fs/promises';
import { join, relative } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const DIR = new URL('../src/look/', import.meta.url);

test('src/look/ matches src/look.sha256', async () => {
  const entries = await readdir(fileURLToPath(DIR), { recursive: true, withFileTypes: true });
  const files = entries.filter((e) => e.isFile()).map((e) => relative(fileURLToPath(DIR), join(e.parentPath, e.name))).sort();
  const lines = await Promise.all(files.map(async (f) => `${createHash('sha256').update(await readFile(new URL(f, DIR))).digest('hex')}  ${f}\n`));
  assert.equal(await readFile(new URL('../look.sha256', DIR), 'utf8'), lines.join(''));
});

test('each font has its licence beside it', async () => {
  const names = await readdir(new URL('fonts/', DIR));
  assert.deepEqual(names.sort(), ['OFL-IBMPlexMono.txt', 'OFL-RedHat.txt', 'mono.woff2', 'rhd.woff2', 'rht.woff2']);
});
