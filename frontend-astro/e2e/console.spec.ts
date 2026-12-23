/**
 * No page may log a console error, throw, or load a resource that fails, in either theme.
 *
 * @remarks
 * The theme follows the system setting (the pages ship no script to switch it), so each run emulates
 * one. The home page ships no JavaScript at all.
 *
 * @packageDocumentation
 */

import { expect, test } from '@playwright/test';

import { mockApi } from './support/mock-api';

for (const scheme of ['light', 'dark'] as const) {
  for (const path of ['/', '/items']) {
    test(`${path} logs no console error (${scheme})`, async ({ page }) => {
      const problems: string[] = [];
      page.on('console', (message) => {
        if (message.type() === 'error') problems.push(`console: ${message.text()}`);
      });
      page.on('pageerror', (error) => problems.push(`pageerror: ${error.message}`));
      page.on('response', (response) => {
        if (response.status() >= 400)
          problems.push(`${String(response.status())} ${response.url()}`);
      });
      await page.emulateMedia({ colorScheme: scheme });
      await mockApi(page);

      await page.goto(path);
      await page.waitForLoadState('networkidle');

      expect(problems).toEqual([]);
    });
  }
}

test('the page follows the system theme', async ({ page }) => {
  await mockApi(page);
  const background = async (): Promise<string> =>
    page.evaluate(() => getComputedStyle(document.body).backgroundColor);

  await page.emulateMedia({ colorScheme: 'light' });
  await page.goto('/');
  const light = await background();
  await page.emulateMedia({ colorScheme: 'dark' });

  // The page may fade between the two, so wait for the change.
  await expect.poll(background).not.toBe(light);
});

test('the home page ships no script', async ({ request }) => {
  const html = await (await request.get('/')).text();

  expect(html).not.toMatch(/<script/i);
});
