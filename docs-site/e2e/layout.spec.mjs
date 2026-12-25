// Every page on a small and a middle screen and with large letters: no sideways scroll, a box that scrolls is a tab
// stop, a drawing wider than the screen says so, and nothing moves while the page loads.
import { expect, test } from '@playwright/test';

import { all as pages, root } from './pages.mjs';

const LARGE = 'html { font-size: 200% !important; }';
const sizes = [
  { name: '320px', width: 320 },
  { name: '360px', width: 360 },
  { name: '390px', width: 390 },
  { name: '768px', width: 768 },
  { name: '820px', width: 820 },
  { name: '1280px', width: 1280 },
  { name: '1280px, letters twice as large', width: 1280, style: LARGE },
  { name: '390px, letters twice as large', width: 390, style: LARGE },
];

for (const { name, width, style } of sizes) {
  test(`no page scrolls sideways and every box that scrolls takes the keyboard, ${name}`, async ({ page }) => {
    test.slow();
    await page.setViewportSize({ width, height: 800 });
    for (const path of pages) {
      await page.goto(path);
      if (style) await page.addStyleTag({ content: style });
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth), path).toBeLessThanOrEqual(0);
      // the script that sets the tab stop runs after a resize is seen, so poll
      await expect
        .poll(() => page.evaluate(() => [...document.querySelectorAll('.ls-table, .diagram, .expressive-code pre')].filter((box) => box.clientWidth && box.scrollWidth > box.clientWidth + 1 !== (box.getAttribute('tabindex') === '0')).map((box) => box.getAttribute('aria-label') ?? box.className).concat(
          // any other box that scrolls: the keyboard must reach it too
          [...document.querySelectorAll('body *')].filter((e) => e.clientWidth && e.scrollWidth > e.clientWidth + 1 && e.tabIndex < 0 && /auto|scroll/.test(getComputedStyle(e).overflowX) && !e.querySelector('[role="tab"]')).map((e) => `${e.tagName} ${e.textContent.trim().slice(0, 40)}`),
        )), { message: path })
        .toEqual([]);
    }
  });
}

test('a table or code box that scrolls has a name and moves by keyboard', async ({ page }) => {
  await page.setViewportSize({ width: 320, height: 800 });
  let moved = 0;
  for (const path of pages) {
    await page.goto(path);
    const boxes = page.locator('.ls-table[tabindex="0"], .expressive-code pre[tabindex="0"]');
    if ((await boxes.count()) === 0) continue;
    const box = boxes.first();
    await expect(box).toHaveAttribute('aria-label', /\S/);
    await box.focus();
    await page.keyboard.press('ArrowRight');
    await expect.poll(() => box.evaluate((b) => b.scrollLeft), { message: path }).toBeGreaterThan(0);
    moved++;
  }
  expect(moved, 'no page has a box that scrolls: the test proves nothing').toBeGreaterThan(0);
});

test('a drawing wider than the screen carries the hint, and no other does', async ({ page }) => {
  await page.setViewportSize({ width: 320, height: 800 });
  let wide = 0;
  for (const path of pages) {
    await page.goto(path, { waitUntil: 'networkidle' });
    const drawings = await page.evaluate(() => [...document.querySelectorAll('.diagram')].map((d) => ({ wide: d.scrollWidth > d.clientWidth + 1, hint: d.nextElementSibling?.classList.contains('ls-wide-hint') ?? false })));
    expect(drawings.filter((d) => d.wide !== d.hint), path).toEqual([]);
    wide += drawings.filter((d) => d.wide).length;
  }
  expect(wide, 'no drawing is wider than the screen: the test proves nothing').toBeGreaterThan(0);
});

// a phone is measured slowed, in site.spec.mjs
for (const width of [1280]) {
  test(`the layout does not shift while a page loads, ${width}px`, async ({ page }) => {
    test.slow();
    await page.setViewportSize({ width, height: 800 });
    await page.addInitScript(() => {
      window.shift = 0;
      new PerformanceObserver((list) => {
        for (const entry of list.getEntries()) if (!entry.hadRecentInput) window.shift += entry.value;
      }).observe({ type: 'layout-shift', buffered: true });
    });
    for (const path of pages) {
      await page.goto(path, { waitUntil: 'networkidle' });
      expect(await page.evaluate(() => document.fonts.ready.then(() => window.shift)), path).toBeLessThan(0.05);
    }
  });
}

// The long guides: a chapter marked done stays so after a reload; where storage is blocked the marks still work.
const guide = `${root}setup/gke/`;
const marks = async (page) => {
  const button = page.locator('button[data-chapter]').first();
  await expect(button).not.toHaveAttribute('data-done');
  await expect(button).toHaveAccessibleName(/^Mark chapter \d+ as done$/);
  await button.click();
  await expect(button).toHaveAttribute('data-done', '');
  await expect(button).toHaveAccessibleName(/^Chapter \d+ is done$/);
  // the label says the state; aria-pressed would make a screen reader add "pressed"
  await expect(button).not.toHaveAttribute('aria-pressed');
  await expect(page.locator('.ls-progress [data-count]')).toHaveText(/^1 of \d+ setup chapters done$/);
  return button;
};

test('a chapter marked done is still done after a reload', async ({ page }) => {
  await page.goto(guide);
  const button = await marks(page);
  await page.reload();
  await expect(button).toHaveAttribute('data-done', '');
  await expect(button).toHaveAccessibleName(/^Chapter \d+ is done$/);
  await expect(page.locator('.ls-progress [data-count]')).toHaveText(/^1 of \d+ setup chapters done$/);
});

test('the chapter marks work where storage is blocked', async ({ page }) => {
  const errors = [];
  page.on('pageerror', (error) => errors.push(error.message));
  await page.addInitScript(() => Object.defineProperty(window, 'localStorage', { get() { throw new DOMException('blocked', 'SecurityError'); } }));
  await page.goto(guide);
  await marks(page);
  // Starlight's own theme script throws "blocked" here; an error of the chapter marks names their code
  expect(errors.filter((e) => e.includes('Chapter') || e.includes('ls-'))).toEqual([]);
});

// A long message in a first column once left the other columns a few letters wide.
test('no column of a table is squeezed, and a tablet shows every column', async ({ page }) => {
  test.setTimeout(180_000);
  let stacked = 0;
  for (const width of [1280, 820]) {
    await page.setViewportSize({ width, height: 900 });
    for (const path of pages) {
      await page.goto(path, { waitUntil: 'load' });
      const found = await page.evaluate(() => [...document.querySelectorAll('.ls-table')].filter((t) => t.checkVisibility()).flatMap((t) => {
        const rows = [...t.querySelectorAll('tbody tr')], block = rows.length > 0 && getComputedStyle(rows[0]).display === 'block';
        if (block) return [t.scrollWidth > t.clientWidth + 1 ? 'cut' : 'stacked'];
        const squeezed = rows.flatMap((r) => [...r.cells]).filter((c) => c.textContent.trim().length > 40 && c.getBoundingClientRect().width < 90);
        return squeezed.slice(0, 2).map((c) => `${Math.round(c.getBoundingClientRect().width)} px for "${c.textContent.trim().slice(0, 40)}"`);
      }));
      stacked += found.filter((f) => f === 'stacked').length;
      expect(found.filter((f) => f !== 'stacked'), `${path} ${width}`).toEqual([]);
    }
  }
  expect(stacked, 'no table is stacked on a tablet: the test proves nothing').toBeGreaterThan(0);
});

test('no drawing asks a reader with a small laptop to swipe', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 900 });
  for (const path of pages) {
    await page.goto(path, { waitUntil: 'networkidle' });
    await expect(page.locator('.ls-wide-hint'), path).toHaveCount(0);
  }
});
