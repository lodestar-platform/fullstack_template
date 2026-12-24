// A copy adopted under another name (infra/adapt/adopt.sh) builds its own site: its name, links that lead
// somewhere, no star, and nothing of the template repository's name or its platform's addresses.
import { expect, test } from '@playwright/test';
import { execFileSync } from 'node:child_process';
import { cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = fileURLToPath(new URL('../../', import.meta.url));
const CONF = { SERVICE_NAME: 'acme_orders', DOMAIN: 'acme.example.test', REGISTRY: 'ghcr.io/acme/orders', REPOSITORY: 'acme/orders' };

// A copy of the tracked files in a folder of its own, as a repository, and a way to run commands in it.
function copyOfTemplate() {
  // beside the installed packages: Astro cannot build a copy that shares no parent folder with them (/tmp and /home)
  mkdirSync(join(ROOT, 'docs-site/test-results'), { recursive: true });
  const copy = mkdtempSync(join(ROOT, 'docs-site/test-results/adopted-'));
  // NODE_PATH as pnpm sets it: the build's chunks find the native packages through it
  const env = { ...process.env, ADOPT_CONF: join(copy, '.adopt-test.conf'), NODE_PATH: join(ROOT, 'docs-site/node_modules/.pnpm/node_modules') };
  for (const name of ['SITE_REPOSITORY', 'SITE_URL', 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE']) delete env[name];
  const run = (command, args, cwd = copy) => execFileSync(command, args, { cwd, env, encoding: 'utf8', stdio: 'pipe' });
  for (const file of run('git', ['ls-files', '-z', '--cached', '--others', '--exclude-standard'], ROOT).split('\0').filter(Boolean)) {
    mkdirSync(join(copy, dirname(file)), { recursive: true });
    cpSync(join(ROOT, file), join(copy, file), { verbatimSymlinks: true });
  }
  run('git', ['init', '-q']);
  run('git', ['add', '-A']);
  return { copy, env, run };
}

// Builds the copy's site with the installed packages, without the build caches Astro and Vite keep beside them.
function build({ copy, run }) {
  const site = join(copy, 'docs-site');
  mkdirSync(join(site, 'node_modules'));
  for (const name of readdirSync(join(ROOT, 'docs-site/node_modules'))) {
    if (name !== '.astro' && name !== '.vite') symlinkSync(join(ROOT, 'docs-site/node_modules', name), join(site, 'node_modules', name));
  }
  run(process.execPath, ['node_modules/astro/bin/astro.mjs', 'build'], site);
  return join(site, 'dist');
}

// Opens a built page without a server, and returns the address of every picture the site's host is asked for.
// picture: what that host answers for /brand/.
async function open(page, dist, base, path, picture) {
  const asked = [];
  await page.route('http://site.test/**', (route) => {
    const { pathname } = new URL(route.request().url());
    if (pathname.startsWith('/brand/')) {
      asked.push(pathname);
      return route.fulfill(picture ? { contentType: 'image/svg+xml', body: picture } : { status: 404, body: '' });
    }
    const file = pathname.slice(base.length).replace(/(^|\/)$/, '$1index.html');
    return existsSync(join(dist, file)) ? route.fulfill({ path: join(dist, file) }) : route.fulfill({ status: 404, body: '' });
  });
  await page.goto(`http://site.test${base}${path}`, { waitUntil: 'networkidle' });
  return asked;
}

const PICTURE = '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024"><rect width="1024" height="1024" fill="#f2b84b"/></svg>';

test("the template's own repository shows its logo in the start page's opening, and is written Fullstack template", async ({ browser }) => {
  test.setTimeout(300_000);
  const own = copyOfTemplate();
  try {
    own.env.SITE_REPOSITORY = 'acme-platform/fullstack_template';
    const dist = build(own);
    const tops = [];
    for (const picture of [PICTURE, null]) {
      const page = await browser.newPage();
      const asked = await open(page, dist, '/fullstack_template/', '', picture);
      expect(asked).toEqual(['/brand/fullstack-template.svg']);
      const logo = page.locator('.ls-open img.own-logo');
      await expect(logo).toHaveAttribute('alt', '');
      expect(await logo.evaluate((i) => [i.naturalWidth > 0, getComputedStyle(i).visibility])).toEqual(picture ? [true, 'visible'] : [false, 'hidden']);
      tops.push(await page.locator('.ls-open h1').evaluate((h) => h.getBoundingClientRect().top));
      await expect(page.locator('img.own-logo')).toHaveCount(1);
      await expect(page).toHaveTitle('Fullstack template | Fullstack template');
      await page.close();
    }
    // a picture that is missing keeps its space
    expect(tops[1]).toBe(tops[0]);

    const page = await browser.newPage();
    expect(await open(page, dist, '/fullstack_template/', 'getting-started/', PICTURE)).toEqual([]);
    const holding = readdirSync(dist, { recursive: true }).filter((f) => f.endsWith('.html') && /Fullstack Template/.test(readFileSync(join(dist, f), 'utf8')));
    expect(holding).toEqual([]);
    await page.close();
  } finally {
    rmSync(own.copy, { recursive: true, force: true });
  }
});

test('an adopted copy builds its site under its own name', async ({ page }) => {
  test.setTimeout(300_000);
  const adopted = copyOfTemplate();
  const { copy, env, run } = adopted;
  try {
    writeFileSync(env.ADOPT_CONF, Object.entries(CONF).map(([key, value]) => `${key}="${value}"\n`).join(''));
    run('bash', ['infra/adapt/adopt.sh']);

    const dist = build(adopted);
    const all = readdirSync(dist, { recursive: true }).filter((f) => statSync(join(dist, f)).isFile());
    const text = all.filter((f) => /\.(html|xml|js|css|json|svg|txt)$/.test(f));
    const holding = (words, among) => among.filter((f) => words.test(readFileSync(join(dist, f), 'utf8')));
    // by shape, since no name is written here: the template's repository, and any address of a <brand>-platform owner
    expect(holding(/fullstack_template|(github\.com|ghcr\.io)\/[\w-]+-platform\b|[\w-]+-platform\.github\.io/i, text)).toEqual([]);

    const broken = [];
    const pages = all.filter((f) => f.endsWith('.html'));
    for (const file of pages) {
      const page = readFileSync(join(dist, file), 'utf8');
      for (const [, address] of page.matchAll(/\s(?:href|src)="(\/[^"#?]*)/g)) {
        const target = address.startsWith('/orders/') ? address.slice('/orders/'.length) : undefined;
        if (target === undefined || !all.includes(target === '' || target.endsWith('/') ? `${target}index.html` : target)) broken.push(`${file}: ${address}`);
      }
    }
    expect(broken).toEqual([]);

    const home = readFileSync(join(dist, 'index.html'), 'utf8');
    expect(home).toMatch(/<a class="ls-brand[^"]*" href="\/orders\/"[^>]*>[\s\S]*?orders<\/a>/);
    expect(home).not.toMatch(/<a class="ls-brand[^"]*"[^>]*>\s*<svg/);
    expect(home).toContain('<title>orders | orders</title>');
    expect(home).toContain('href="https://github.com/acme/orders/blob/main/wiki/README.md"');
    expect(home).toContain('content="https://acme.github.io/orders/og/index.png"');
    expect(pages.length).toBeGreaterThan(10);

    // a copy asks its host for no picture
    expect(await open(page, dist, '/orders/', '', PICTURE)).toEqual([]);
    await expect(page.locator('img')).toHaveCount(0);
  } finally {
    rmSync(copy, { recursive: true, force: true });
  }
});
