// What must stay true of every page of the built site: the list is complete, each page is light and has text, the menu
// and the search lead to it, and the keyboard works on one page of each kind.
import { expect, test } from '@playwright/test';
import { readdirSync, readFileSync } from 'node:fs';

import { all, DIST as dist, pages, root } from './pages.mjs';

// 20 percent above the largest page of 2026-12-24 (213601 bytes as sent, 14 requests).
const BUDGET = { bytes: 256_000, requests: 17 };
// one page of each kind: the start page, a text page, a long guide, a reference page with a wide table, the 404 page
const KINDS = ['', 'getting-started/', 'setup/gke/', 'frontend-choice/', '404.html'].map((p) => root + p);
const TEXT_PAGE = KINDS[1];

test('the sitemap holds every page of dist/', () => {
  // a redirect is not a page
  const built = readdirSync(dist, { recursive: true })
    .filter((f) => f.endsWith('.html') && f !== '404.html' && !readFileSync(new URL(f, dist), 'utf8').includes('http-equiv="refresh"'))
    .map((f) => root + f.replace(/index\.html$/, ''));
  expect(built.length).toBeGreaterThan(1);
  expect([...pages].sort()).toEqual(built.sort());
});

// A phone on a slow line. Bytes and requests do not depend on the runner's speed.
for (const path of all) {
  test(`${path} is light, holds text and does not shift on a slow phone`, async ({ browser }) => {
    const context = await browser.newContext({ viewport: { width: 390, height: 844 }, deviceScaleFactor: 3, isMobile: true, hasTouch: true });
    const page = await context.newPage();
    const cdp = await context.newCDPSession(page);
    await cdp.send('Network.emulateNetworkConditions', { offline: false, latency: 150, downloadThroughput: 200_000, uploadThroughput: 93_750 });
    await cdp.send('Emulation.setCPUThrottlingRate', { rate: 4 });
    await page.addInitScript(() => {
      window.shift = 0;
      new PerformanceObserver((list) => {
        for (const entry of list.getEntries()) if (!entry.hadRecentInput) window.shift += entry.value;
      }).observe({ type: 'layout-shift', buffered: true });
    });
    const requests = [];
    page.on('requestfinished', (request) => requests.push(request));
    await page.goto(path, { waitUntil: 'networkidle' });
    // the search box loads when the browser is idle: count it on every page, however slow the machine
    await page.locator('#starlight__search input').waitFor({ state: 'attached' });
    await page.waitForLoadState('networkidle');
    await page.waitForTimeout(500);
    expect(await page.evaluate(() => document.fonts.ready.then(() => window.shift)), 'layout shift').toBeLessThan(0.05);
    const sizes = await Promise.all(requests.map(async (r) => (await r.sizes()).responseBodySize));
    expect(sizes.reduce((a, b) => a + b, 0), 'bytes sent').toBeLessThanOrEqual(BUDGET.bytes);
    expect(requests.length, requests.map((r) => r.url()).join('\n')).toBeLessThanOrEqual(BUDGET.requests);
    const words = await page.locator('main').innerText();
    expect(words.split(/\s+/).filter(Boolean).length, 'words on the page').toBeGreaterThan(40);
    await context.close();
  });
}

test('every page is in the menu, and the menu says where the reader is', async ({ page }) => {
  for (const path of pages.filter((p) => p !== root)) {
    await page.goto(path);
    const menu = await page.locator('#starlight__sidebar a').evaluateAll((links) => links.map((a) => [a.getAttribute('href'), a.getAttribute('aria-current')]));
    expect(menu.filter(([, current]) => current === 'page').map(([href]) => href), path).toEqual([path]);
    expect(pages.filter((p) => p !== root && !menu.some(([href]) => href === p)), path).toEqual([]);
  }
});

test('the search finds each page by a word of its title among the first five hits', async ({ page }) => {
  await page.goto(TEXT_PAGE);
  const missed = await page.evaluate(async ({ paths, root }) => {
    const search = await import(`${root}pagefind/pagefind.js`);
    const found = [];
    // the start page is one click from every page, on the brand
    for (const path of paths.filter((p) => p !== root)) {
      const title = new DOMParser().parseFromString(await (await fetch(path)).text(), 'text/html').querySelector('h1').textContent.trim();
      let hit = false;
      for (const word of title.split(/[^\p{L}\p{N}-]+/u).filter((w) => w.length > 3)) {
        const top = await Promise.all((await search.search(word)).results.slice(0, 5).map((r) => r.data()));
        hit ||= top.some((r) => new URL(r.url, location.origin).pathname === path);
      }
      if (!hit) found.push(`${path} (${title})`);
    }
    return found;
  }, { paths: pages, root });
  expect(missed).toEqual([]);
});

// Tab through the page until the focus leaves it or comes round again.
const walk = async (page) => {
  const bad = [];
  let stops = 0;
  for (; stops < 150; stops++) {
    await page.keyboard.press('Tab');
    const stop = await page.evaluate(() => {
      const e = document.activeElement;
      if (!e || e === document.body) return null;
      const again = e.dataset.walked === '';
      e.dataset.walked = '';
      const style = getComputedStyle(e);
      const box = e.getBoundingClientRect();
      const shown = box.width > 1 && box.height > 1 && box.bottom > 0 && box.right > 0 && box.left < innerWidth && box.top < innerHeight;
      const ring = style.outlineStyle !== 'none' && parseFloat(style.outlineWidth) >= 1;
      return { again, fault: shown && ring ? '' : `${e.tagName} "${e.textContent.trim().slice(0, 40)}" ${shown ? 'has no visible focus' : 'is out of sight'}` };
    });
    if (!stop || stop.again) break;
    if (stop.fault) bad.push(stop.fault);
  }
  return { stops, bad };
};

for (const path of KINDS) {
  for (const width of [390, 1280]) {
    test(`keyboard: ${path}, ${width}px: skip link, then a visible focus on each stop`, async ({ page }) => {
      await page.setViewportSize({ width, height: 800 });
      await page.goto(path, { waitUntil: 'networkidle' });
      await page.keyboard.press('Tab');
      const skip = page.locator('a[href="#_top"]').first();
      await expect(skip).toBeFocused();
      await expect(skip).toBeInViewport();
      await page.keyboard.press('Enter');
      await expect(page).toHaveURL(/#_top$/);
      await page.goto('about:blank');
      await page.goto(path, { waitUntil: 'networkidle' });
      const { stops, bad } = await walk(page);
      expect(stops).toBeGreaterThan(3);
      expect(bad).toEqual([]);
    });
  }
}

test('keyboard: the phone menu opens, takes the focus on, closes by Escape and gives the focus back', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto(TEXT_PAGE);
  const button = page.locator('button.sl-menu-button');
  const menu = page.locator('#starlight__sidebar');
  await button.focus();
  await page.keyboard.press('Enter');
  await expect(menu).toBeVisible();
  await page.keyboard.press('Tab');
  await expect.poll(() => menu.evaluate((m) => m.contains(document.activeElement))).toBe(true);
  await page.keyboard.press('Escape');
  await expect(menu).toBeHidden();
  await expect(button).toBeFocused();
});

for (const width of [390, 1280]) {
  test(`keyboard: the search opens, closes by Escape and gives the focus back, ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 800 });
    await page.goto(TEXT_PAGE, { waitUntil: 'networkidle' });
    const button = page.locator('button[data-open-modal]');
    await expect(button).toBeEnabled();
    await button.focus();
    await page.keyboard.press('Enter');
    await expect(page.locator('#starlight__search input')).toBeFocused();
    await page.keyboard.press('Escape');
    await expect(page.locator('#starlight__search input')).toBeHidden();
    await expect(button).toBeFocused();
  });
}
