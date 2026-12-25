/**
 * Root application layout (App Router).
 *
 * @remarks
 * Provides the global UI shell:
 * - Global CSS & theme (with light/dark toggle)
 * - Accessibility skip-link
 * - Global client providers (React Query, Toast system)
 * - Persistent, responsive top navigation
 *
 * @packageDocumentation
 */

import { headers } from 'next/headers';
import type { ReactNode, JSX } from 'react';
import '@/styles/globals.css';

import { GlobalHeader } from './(ui)/global-header';
import { GlobalProviders } from './(ui)/global-providers';
import { ThemeProvider } from './(ui)/theme-provider';
import { THEME_INIT_SCRIPT } from './(ui)/theme-script';

export const metadata = {
  title: 'Web App',
  description: 'Frontend UI for Web App',
};

/**
 * RootLayout (Server Component).
 *
 * @param props - Layout children.
 * @returns Root application UI shell.
 *
 * @public
 */
export default async function RootLayout({
  children,
}: {
  children: ReactNode;
}): Promise<JSX.Element> {
  // Per-request CSP nonce minted by proxy.ts and forwarded as `x-nonce`.
  // Next.js reads the same nonce out of the CSP header and applies it to its
  // inline bootstrap scripts, so mirroring it here on `<html>` lets the App
  // Router hydrate under a strict CSP with no `'unsafe-inline'`.
  const nonce = (await headers()).get('x-nonce') ?? undefined;
  return (
    <html lang="en" suppressHydrationWarning nonce={nonce}>
      <head>
        {/* Sets the theme class before first paint. It carries the request nonce, so the CSP needs no
            'unsafe-inline'. Only <html> suppresses the hydration warning (its class is set before React runs). */}
        <script nonce={nonce} dangerouslySetInnerHTML={{ __html: THEME_INIT_SCRIPT }} />
      </head>
      <body>
        <div dangerouslySetInnerHTML={{ __html: '<button></button>' }} />
        <a
          href="#main"
          className="sr-only focus:not-sr-only focus:absolute focus:top-4 focus:left-4 focus:z-50 focus:rounded-sm focus:bg-buttonPrimary focus:px-4 focus:py-2 focus:text-white"
        >
          Skip to content
        </a>
        <ThemeProvider>
          <GlobalHeader />
          <GlobalProviders>
            <main id="main" className="mx-auto max-w-6xl px-6 py-6">
              {children}
            </main>
          </GlobalProviders>
          <div id="toast-root" />
        </ThemeProvider>
      </body>
    </html>
  );
}
