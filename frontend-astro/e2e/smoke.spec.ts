/**
 * Smoke tests for the built site. The API is answered by a fixture, so no backend is needed.
 *
 * @packageDocumentation
 */

import { expect, test } from '@playwright/test';

import { mockApi } from './support/mock-api';

test.describe('Frontend (Astro)', () => {
  test('should load the home page', async ({ page }) => {
    await page.goto('/');
    await page.waitForLoadState('domcontentloaded');
    await expect(page).toHaveTitle(/Your Service Name/);
    await expect(page.locator('main')).toBeVisible();
  });

  test('should load static assets (CSS)', async ({ page }) => {
    await page.goto('/');
    await page.waitForLoadState('domcontentloaded');

    const cssLinkCount = await page.evaluate(
      () => document.querySelectorAll('link[rel="stylesheet"]').length,
    );

    expect(cssLinkCount).toBeGreaterThan(0);
  });

  test('should load items page', async ({ page }) => {
    await mockApi(page);
    await page.goto('/items');
    await page.waitForLoadState('domcontentloaded');

    await expect(page.locator('h1')).toHaveText('Items');
  });

  test('should answer an unknown path with the not-found page', async ({ page }) => {
    const response = await page.goto('/no-such-page');

    expect(response?.status()).toBe(404);
    await expect(page.locator('h1')).toHaveText('Page not found');
  });
});

test.describe('Routing', () => {
  test('should serve the liveness probe (/healthz)', async ({ request }) => {
    const response = await request.get('/healthz');

    expect(response.status()).toBe(200);
  });
});
