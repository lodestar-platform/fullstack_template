// Checks on the built site (dist/): missing files fail them.
import { expect, test } from '@playwright/test';
import { readFile } from 'node:fs/promises';

import { site } from '../src/lib/repo.mjs';
import { DIST, root, files, htmlFiles } from './pages.mjs';

const html = await Promise.all(htmlFiles.map(async (f) => [f, await readFile(new URL(f, DIST), 'utf8')]));
const meta = (page, name) => page.match(new RegExp(`<meta (?:property|name)="${name}" content="([^"]*)"`))?.[1];

test('the site ships its own fonts only from _astro/', () => {
  expect(files.filter((f) => /\.(ttf|woff2?)$/i.test(f) && !f.startsWith('_astro/'))).toEqual([]);
});

test('every page has its own title, description and link preview card', async () => {
  const seen = { card: new Set(), description: new Set(), title: new Set() };
  for (const [file, page] of html) {
    const card = meta(page, 'og:image');
    const description = meta(page, 'description');
    expect(card, file).toMatch(/\/og\/.+\.png$/);
    expect(card.startsWith(new URL(root, site).href), `${file}: ${card}`).toBe(true);
    expect(meta(page, 'twitter:image'), file).toBe(card);
    expect(meta(page, 'og:image:alt'), file).toBe(meta(page, 'og:title'));
    expect(description, file).toBeTruthy();
    const title = page.match(/<title>([^<]+)<\/title>/)?.[1];
    expect(title, file).toBeTruthy();
    expect(seen.title.has(title), `${file}: the title ${title} is another page's`).toBe(false);
    seen.title.add(title);
    expect(seen.card.has(card), `${file}: card ${card} is another page's`).toBe(false);
    expect(seen.description.has(description), `${file}: the description is another page's`).toBe(false);
    seen.card.add(card);
    seen.description.add(description);
    const png = await readFile(new URL(new URL(card).pathname.slice(root.length), DIST));
    expect([png.toString('latin1', 1, 4), png.readUInt32BE(16), png.readUInt32BE(20)], card).toEqual(['PNG', 1200, 630]);
  }
});

// The plans of a platform are numbered; a reader gets no such number.
// What a reader, a screen reader or a link preview gets: the text, and the attributes that hold words.
const words = (page) => {
  const body = page.replace(/<(script|style)\b[\s\S]*?<\/\1>/g, ' ');
  const attributes = [...body.matchAll(/\s(?:alt|title|content|aria-label|data-label)="([^"]*)"/g)].map((m) => m[1]);
  return [body.replace(/<[^>]+>/g, ' '), ...attributes].join('\n');
};
const PLAN_NUMBER = /\bP[0-6]b?\b/;

test('the plan number check reads text and attributes', () => {
  for (const page of ['<p>Planned (P5)</p>', '<img alt="the P2b charts">', '<h2>P0: Move</h2>']) expect(words(page)).toMatch(PLAN_NUMBER);
  expect(words('<h2 id="p6-a-cluster">A cluster</h2><script>P1</script>')).not.toMatch(PLAN_NUMBER);
});

test('no built page shows an internal plan number', () => {
  expect(html.length).toBeGreaterThan(1);
  for (const [file, page] of html) expect(words(page).match(PLAN_NUMBER), file).toBeNull();
});

// Anchors and labels point at ids, so an id may stand only once in a page.
const twice = (page) => {
  const ids = [...page.replace(/<(script|style)\b[\s\S]*?<\/\1>/g, ' ').matchAll(/<[^>]*?\sid="([^"]+)"/g)].map((m) => m[1]);
  return [...new Set(ids.filter((id, i) => ids.indexOf(id) !== i))];
};

test('no built page holds an id twice', () => {
  expect(twice('<p id="a"></p><span class="x" id="a"></span><p id="b"></p>')).toEqual(['a']);
  expect(html.map(([file, page]) => [file, twice(page)]).filter(([, ids]) => ids.length)).toEqual([]);
});

// A check block: the line that says what to check, the command under it, and what comes out where the guide says it.
test('every check block of the guides holds its line, its command and what follows it', async ({ page }) => {
  let blocks = 0, commands = 0;
  for (const [file, source] of html) {
    if (!source.includes('class="ls-check')) continue;
    await page.goto(root + file.replace(/index\.html$/, ''));
    const found = await page.evaluate(() => ({
      loose: [...document.querySelectorAll('p.ls-check')].filter((p) => !p.parentElement.matches('.ls-checks')).map((p) => p.textContent),
      blocks: [...document.querySelectorAll('.ls-checks')].map((b) => ({
        line: b.firstElementChild.matches('p.ls-check') ? b.firstElementChild.textContent.trim() : '',
        command: !!b.querySelector('.expressive-code'),
        list: !!b.nextElementSibling?.matches('ul, ol'),
        // a command left outside, right after the check's own line
        cut: b.children.length === 1 && !!b.nextElementSibling?.matches('.expressive-code'),
      })),
    }));
    expect(found.loose, file).toEqual([]);
    for (const block of found.blocks) {
      expect(block.line, file).toMatch(/^Check/);
      expect(block.cut, `${file}: ${block.line}`).toBe(false);
      // one sentence that ends in a colon announces its command, or the list of what to see
      if (/^Check[^.]*:$/.test(block.line)) expect(block.command || block.list, `${file}: ${block.line}`).toBe(true);
      blocks++;
      commands += block.command;
    }
  }
  expect(blocks, 'no page has a check block: the test proves nothing').toBeGreaterThan(20);
  expect(commands, 'no check block holds a command: the test proves nothing').toBeGreaterThan(10);
});

// Works is the normal case and carries no mark: the map's points are steps on solid lines, plain gold stars, or dots
// on the site of a copy, whose brand has no star.
test('no built page shows a state mark, a legend or a label of what works', () => {
  for (const [file, page] of html) {
    expect(page, file).not.toContain('viewBox="-24 -24 48 48"');
    expect(page, file).not.toMatch(/class="ls-(key|status|state|pill)\b|Works today/);
  }
});

for (const [size, width] of [['drawing', 1280], ['list', 390]]) {
  test(`the start page steps are gold stars, or dots without the brand star: ${size}`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    await page.goto(root);
    const own = (await page.locator('.ls-brand svg').count()) > 0;
    const map = page.locator(size === 'drawing' ? '.ls-dots' : '.ls-list');
    await expect(map).toBeVisible();
    await expect(map.locator('polygon')).toHaveCount(own ? 5 : 0);
    await expect(map.locator('circle')).toHaveCount(own ? 0 : 5);
    const styles = await map.locator('circle, polygon, path').evaluateAll((all) => all.map((e) => [e.tagName, getComputedStyle(e).fill, getComputedStyle(e).strokeDasharray]));
    for (const [tag, fill, dashes] of styles) expect([tag, fill, dashes]).toEqual([tag, tag === 'path' ? 'none' : 'rgb(242, 184, 75)', 'none']);
  });
}

test('no browser title says a name twice', () => {
  for (const [file, page] of html) {
    const [name, ...rest] = page.match(/<title>([^<]*)/)[1].split(' | ');
    expect(rest, file).not.toContain(name);
  }
});
