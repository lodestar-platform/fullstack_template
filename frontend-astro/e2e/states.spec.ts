/**
 * What the items page shows when the API is slow or down, and without JavaScript.
 *
 * @packageDocumentation
 */

import { expect, test } from '@playwright/test';

import { ITEMS, mockApi } from './support/mock-api';
import { API_PATH } from '../src/static-paths';

test('a failing API shows the error state and a retry', async ({ page }) => {
  await mockApi(page, { items: 'down' });
  await page.goto('/items');

  await expect(page.locator('main')).toContainText('Failed to load items.');
  const retry = page.getByRole('button', { name: 'Retry' });
  await expect(retry).toBeVisible();

  // The API comes back: the retry loads the list.
  await page.unroute(`**${API_PATH}/items?*`);
  await mockApi(page);
  await retry.click();

  await expect(page.locator('td', { hasText: ITEMS.items[0]?.name ?? '' })).toBeVisible();
});

test('a slow API shows the loading state', async ({ page }) => {
  let release: () => void = () => {};
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  await page.route(`**${API_PATH}/items?*`, async (route) => {
    await gate;
    await route.fulfill({ json: ITEMS });
  });
  await page.goto('/items');

  await expect(page.getByTestId('skeleton')).toBeVisible();
  release();

  await expect(page.locator('td', { hasText: 'First item' })).toBeVisible();
  await expect(page.getByTestId('skeleton')).toHaveCount(0);
});

test('the page without JavaScript says that it needs it', async ({ browser }) => {
  const context = await browser.newContext({ javaScriptEnabled: false });
  const page = await context.newPage();

  await page.goto('/items');

  // With scripting off the browser renders the <noscript> content: it must be visible inside <main>.
  // (Playwright's text selectors skip <noscript>, so the element is found by its tags.)
  const notice = page.locator('main noscript p');
  await expect(notice).toBeVisible();
  expect(await notice.innerText()).toContain('needs JavaScript');
  await context.close();
});
