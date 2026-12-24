// The platform's site shares the domain. Search must work whether or not it answers for its own search index.
import { expect, test } from '@playwright/test';

import { root } from './pages.mjs';

test('search finds a page by its word while nothing outside this site answers', async ({ page }) => {
  await page.route(
    (url) => !url.pathname.startsWith(root),
    (route) => route.fulfill({ status: 404, body: 'not found' }),
  );
  await page.goto(`${root}getting-started/`);
  await page.locator('button[data-open-modal]').click();
  await page.locator('#starlight__search input').fill('release');
  await expect(page.locator('#starlight__search .pagefind-ui__result').filter({ hasText: 'Releasing' }).first()).toBeVisible();
});
