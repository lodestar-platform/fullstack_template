// Accessibility gate for the built site: axe scans every page in dist/, in the light and the dark theme, and
// fails on any violation (the frontend's tooling: @playwright/test and @axe-core/playwright). Search results and the
// phone menu are scanned open.
import AxeBuilder from '@axe-core/playwright';
import { expect, test } from '@playwright/test';

import { all as pages, root } from './pages.mjs';

const TAGS = ['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', 'wcag22aa'];

const clean = async (page) => {
  const { violations } = await new AxeBuilder({ page }).withTags(TAGS).analyze();
  expect(violations.map((v) => `${v.id} (${v.impact}): ${v.nodes.map((n) => n.target).join(', ')}`)).toEqual([]);
};

test('the build produced pages', () => {
  expect(pages.length).toBeGreaterThan(1);
});

for (const path of pages) {
  for (const colorScheme of ['light', 'dark']) {
    test(`${path} (${colorScheme})`, async ({ page }) => {
      await page.emulateMedia({ colorScheme });
      await page.goto(path);
      // Expressive Code makes a scrolling code block focusable from a script once the page is idle.
      await page.waitForFunction(() =>
        [...document.querySelectorAll('.expressive-code pre')].every(
          (pre) => pre.scrollWidth <= pre.clientWidth || pre.hasAttribute('tabindex'),
        ),
      );
      await clean(page);
    });
  }
}

for (const colorScheme of ['light', 'dark']) {
  test(`search with results (${colorScheme})`, async ({ page }) => {
    await page.emulateMedia({ colorScheme });
    await page.goto(`${root}releasing/`);
    await page.locator('button[data-open-modal]').click();
    await page.locator('#starlight__search input').fill('release');
    await expect(page.locator('#starlight__search .pagefind-ui__result').first()).toBeVisible();
    await clean(page);
  });

  test(`phone menu open (${colorScheme})`, async ({ page }) => {
    await page.emulateMedia({ colorScheme });
    await page.setViewportSize({ width: 390, height: 844 });
    await page.goto(`${root}releasing/`);
    await page.locator('button.sl-menu-button').click();
    await expect(page.locator('#starlight__sidebar')).toBeVisible();
    await clean(page);
  });
}
