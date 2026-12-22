/**
 * No page may break its own Content-Security-Policy, in either theme.
 *
 * @remarks
 * The policy is the one the static server sends. Against a running stack (`E2E_TARGET_URL`) it comes from the
 * server; against `astro preview`, which sends none, the spec gives each page the policy the build wrote for the
 * server, so a missing hash fails here too. Any CSP console message of any type, and any `securitypolicyviolation`
 * event, fails the run. The home page ships no script; `/items` hydrates its island, which needs the hashed blocks.
 *
 * @packageDocumentation
 */

import { expect, test } from '@playwright/test';

import { mockApi } from './support/mock-api';
import { cspProblems, pagePolicy, servePagesWith, TARGET_URL, watch } from './support/csp';

for (const scheme of ['light', 'dark'] as const) {
  for (const path of ['/', '/items', '/no-such-page']) {
    test(`${path} reports no CSP message (${scheme})`, async ({ page }) => {
      const lines = await watch(page);
      await page.emulateMedia({ colorScheme: scheme });
      if (TARGET_URL === undefined) {
        await servePagesWith(page, pagePolicy());
        await mockApi(page);
      }

      const response = await page.goto(path);
      await page.waitForLoadState('networkidle');

      expect(response?.headers()['content-security-policy']).toContain("default-src 'self'");
      expect(await cspProblems(page, lines)).toEqual([]);
    });
  }
}

test('the island on /items runs under the policy', async ({ page }) => {
  const lines = await watch(page);
  if (TARGET_URL === undefined) {
    await servePagesWith(page, pagePolicy());
    await mockApi(page);
  }

  await page.goto('/items');

  // Astro removes the `ssr` attribute from an island once it has hydrated.
  await expect(page.locator('astro-island')).not.toHaveCount(0);
  await expect(page.locator('astro-island[ssr]')).toHaveCount(0);
  expect(await cspProblems(page, lines)).toEqual([]);
});

test('the watcher sees a violation when the policy forbids what the page needs', async ({
  page,
}) => {
  test.skip(TARGET_URL !== undefined, 'the policy of a running stack is not ours to change');
  const lines = await watch(page);
  await servePagesWith(page, "default-src 'none'");
  await mockApi(page);

  await page.goto('/');
  await page.waitForLoadState('networkidle');

  expect((await cspProblems(page, lines)).length).toBeGreaterThan(0);
});
