/**
 * Playwright configuration: the specs run against the built site (`pnpm run build` first), served by
 * `astro preview` on a port of its own. The API is answered by fixtures in the specs, so no backend runs.
 * With `E2E_TARGET_URL` they run against a stack that is already up instead (the edge in front of the static
 * server and the backend); no server is started then, and the CSP specs read the policy the server sends.
 *
 * @packageDocumentation
 */

import { defineConfig, devices } from '@playwright/test';

const port = process.env['E2E_SERVER_PORT'] ?? '4321';
const targetURL = process.env['E2E_TARGET_URL'];
const baseURL = targetURL ?? `http://127.0.0.1:${port}`;

export default defineConfig({
  testDir: './e2e',
  fullyParallel: false,
  forbidOnly: !!process.env['CI'],
  retries: process.env['CI'] ? 2 : 0,
  workers: 1,
  reporter: [['list'], ['html', { open: 'never' }]],
  timeout: 30_000,
  use: { baseURL, trace: 'on-first-retry', screenshot: 'only-on-failure' },
  ...(targetURL === undefined
    ? {
        webServer: {
          command: `pnpm exec astro preview --ignore-lock --host 127.0.0.1 --port ${port}`,
          url: `${baseURL}/healthz`,
          reuseExistingServer: false,
          timeout: 60_000,
        },
      }
    : {}),
  projects: [{ name: 'chromium', use: { ...devices['Desktop Chrome'] } }],
});
