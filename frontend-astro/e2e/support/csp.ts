/**
 * What the CSP specs share: the page policy the server sends, a watcher for every CSP message, and a way to give
 * the built site that policy when no real server sends it.
 *
 * @packageDocumentation
 */

import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

import type { Page } from '@playwright/test';

const KEY = '__cspViolations';

/** The address of a running stack (the edge in front of the static server); unset means the built site on `astro preview`. */
export const TARGET_URL = process.env['E2E_TARGET_URL'];

function findPolicy(node: unknown): string | undefined {
  if (Array.isArray(node)) return node.map(findPolicy).find((found) => found !== undefined);
  if (typeof node !== 'object' || node === null) return undefined;
  for (const [key, value] of Object.entries(node)) {
    if (key === 'Content-Security-Policy' && Array.isArray(value)) return String(value[0]);
    const found = findPolicy(value);
    if (found !== undefined) return found;
  }
  return undefined;
}

/** The policy the server writes for every answer, read from the configuration the build wrote for it. */
export function pagePolicy(): string {
  const file = fileURLToPath(new URL('../../server-config/caddy.json', import.meta.url));
  const policy = findPolicy(JSON.parse(readFileSync(file, 'utf8')));
  if (policy === undefined)
    throw new Error(`no Content-Security-Policy in ${file}: run pnpm run build`);
  return policy;
}

/**
 * Give every page `policy` as a response header, as the server does (`astro preview` sends none).
 *
 * @remarks
 * Only documents are changed; the API fixtures a spec adds later take precedence, as routes added last run first.
 */
export async function servePagesWith(page: Page, policy: string): Promise<void> {
  await page.route('**/*', async (route) => {
    if (route.request().resourceType() !== 'document') return route.fallback();
    const response = await route.fetch();
    return route.fulfill({
      response,
      headers: { ...response.headers(), 'content-security-policy': policy },
    });
  });
}

/** Collect every console message, whatever its type, and every `securitypolicyviolation`, before any page script runs. */
export async function watch(page: Page): Promise<string[]> {
  const lines: string[] = [];
  page.on('console', (message) => lines.push(`${message.type()}: ${message.text()}`));
  page.on('pageerror', (error) => lines.push(`pageerror: ${error.message}`));
  await page.addInitScript((key) => {
    Reflect.set(window, key, []);
    document.addEventListener('securitypolicyviolation', (event) => {
      (Reflect.get(window, key) as string[]).push(
        `${event.violatedDirective} ${event.blockedURI} ${event.sourceFile}:${String(event.lineNumber)} ${event.sample}`,
      );
    });
  }, KEY);
  return lines;
}

/** Every CSP problem seen so far: violation events, and any console message that names the policy, of any type. */
export async function cspProblems(page: Page, lines: string[]): Promise<string[]> {
  const events = await page.evaluate((key) => Reflect.get(window, key) as string[], KEY);
  const messages = lines.filter((line) => /content security policy|refused to|\bcsp\b/i.test(line));
  return [...events.map((event) => `violation: ${event}`), ...messages];
}
