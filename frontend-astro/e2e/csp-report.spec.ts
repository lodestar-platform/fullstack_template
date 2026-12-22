/**
 * A CSP violation on the static site reaches the backend, at the endpoint the page's own policy names
 * (cspReporting.enabled on the release).
 *
 * @remarks
 * Runs only with `CSP_REPORT_MARKER` set, against a running stack (tests/k8s/test_csp_report.py sets
 * it, through `make kind-csp-report-test`; that test then finds the marker in the backend's log). The
 * static server's reporting configuration adds `report-uri` alone, so nothing has to be taken from the
 * response. The test injects a script the policy blocks; nothing in the product changes.
 *
 * @packageDocumentation
 */

import { expect, test } from '@playwright/test';

import { CSP_REPORT_PATH } from '../scripts/server-config.mjs';

const marker = process.env['CSP_REPORT_MARKER'];

test.skip(!marker, 'CSP_REPORT_MARKER is unset (make kind-csp-report-test sets it)');

test('a blocked inline script is reported to the backend', async ({ page }) => {
  // The marker is in the path, which the backend logs (document-uri; the query string is dropped).
  const loaded = await page.goto(`/csp-report-check-${marker}`);
  expect(loaded?.headers()['content-security-policy']).toContain(`report-uri ${CSP_REPORT_PATH}`);

  const report = page.waitForRequest((request) => request.url().endsWith(CSP_REPORT_PATH));
  const violation = page.evaluate(
    () =>
      new Promise<string>((resolve) => {
        document.addEventListener('securitypolicyviolation', (event) => {
          resolve(event.effectiveDirective);
        });
        const script = document.createElement('script');
        script.textContent = 'window.__cspReportCheck = true;';
        document.head.append(script);
      }),
  );
  expect(await violation).toMatch(/^script-src/);
  expect(await page.evaluate(() => Reflect.get(window, '__cspReportCheck'))).toBeUndefined();
  const response = await (await report).response();
  expect(response?.status()).toBe(204);
});
