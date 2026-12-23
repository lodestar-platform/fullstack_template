// @vitest-environment node
/**
 * The CSP and server configuration step, run against small pages written to a temporary folder.
 *
 * @packageDocumentation
 */

import { createHash } from 'node:crypto';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';

import { afterEach, beforeEach, describe, expect, it } from 'vitest';

import {
  buildServerConfig,
  CSP_REPORT_PATH,
  parseContract,
  type AllowedBlock,
  type Contract,
} from './server-config.mjs';

const contract: Contract = {
  headers: { 'Referrer-Policy': 'no-referrer', 'X-Frame-Options': 'DENY' },
  csp: { 'default-src': "'self'", 'frame-ancestors': "'none'" },
  cache: { hashed: 'public, immutable', html: 'no-cache', not_found: 'no-store' },
};
const allowed: AllowedBlock[] = [
  { name: 'boot', kind: 'script', contains: 'boot()', reason: 'starts the page' },
  { name: 'rule', kind: 'style', contains: 'display:contents', reason: 'island layout' },
];
const SCRIPT = 'boot();';
const STYLE = 'a{display:contents}';
const hash = (text: string) => `'sha256-${createHash('sha256').update(text).digest('base64')}'`;
const page = (body: string) =>
  `<!DOCTYPE html><html><head><title>t</title></head><body>${body}</body></html>`;
const listed = `<script>${SCRIPT}</script><style>${STYLE}</style>`;

let dist = '';
const write = (name: string, html: string) => {
  mkdirSync(path.dirname(path.join(dist, name)), { recursive: true });
  writeFileSync(path.join(dist, name), html);
};

type Handler = {
  handler: string;
  response?: { deferred?: boolean; set: Record<string, string[]> };
};
type Route = {
  match?: Array<{ not?: Array<{ path: string[] }>; path?: string[] }>;
  handle: Handler[];
};
type Server = {
  listen: string[];
  routes: Route[];
  errors: { routes: Array<{ handle: Array<{ routes: Route[] }> }> };
};
const server = (config: Record<string, unknown>) =>
  (config as { apps: { http: { servers: { srv0: Server } } } }).apps.http.servers.srv0;
const cacheOf = (route: Route | undefined) => route?.handle[0]?.response?.set['Cache-Control'];
const cspOf = (config: Record<string, unknown>) =>
  server(config).routes[3]?.handle[0]?.response?.set['Content-Security-Policy']?.[0] ?? '';
const withContract = (csp: Record<string, string>): Contract => ({ ...contract, csp });

beforeEach(() => {
  dist = mkdtempSync(path.join(tmpdir(), 'server-config-'));
});
afterEach(() => rmSync(dist, { recursive: true, force: true }));

describe('buildServerConfig', () => {
  it('an inline script that is not in the list fails the build and names the page', () => {
    write('index.html', page(listed));
    write('items/index.html', page(`${listed}<script>evil()</script>`));
    expect(() => buildServerConfig(dist, allowed, contract)).toThrow(
      /items[/\\]index\.html: an inline script is not in the allowed list.*evil/,
    );
  });

  it('an inline style that is not in the list fails the build', () => {
    write('index.html', page(`${listed}<style>b{color:red}</style>`));
    expect(() => buildServerConfig(dist, allowed, contract)).toThrow(
      /index\.html: an inline style is not in the allowed list/,
    );
  });

  it('an event handler attribute or a style attribute fails the build', () => {
    write('a.html', page(`${listed}<button onclick="x()">b</button>`));
    write('b.html', page(`${listed}<p style="color:red">b</p>`));
    write('c.html', page(`${listed}<noscript><p style="color:red">b</p></noscript>`));
    expect(() => buildServerConfig(dist, allowed, contract)).toThrow(
      /a\.html: <button> has a onclick/,
    );
    expect(() => buildServerConfig(dist, allowed, contract)).toThrow(/b\.html: <p> has a style/);
    expect(() => buildServerConfig(dist, allowed, contract)).toThrow(/c\.html: <p> has a style/);
  });

  it('a listed block that no page uses fails the build', () => {
    write('index.html', page(`<script>${SCRIPT}</script>`));
    expect(() => buildServerConfig(dist, allowed, contract)).toThrow(
      /the listed style "rule" is used by no page/,
    );
  });

  it('a block that two entries match fails the build', () => {
    write('index.html', page(listed));
    const twice = [...allowed, { ...allowed[0]!, name: 'again' }];
    expect(() => buildServerConfig(dist, twice, contract)).toThrow(/matches boot and again/);
  });

  it('the header has the hash of every listed block and no unsafe-inline', () => {
    write('index.html', page(listed));
    write('items/index.html', page(`${listed}`));
    const csp = cspOf(buildServerConfig(dist, allowed, contract).plain);
    expect(csp).toBe(
      `default-src 'self'; frame-ancestors 'none'; script-src 'self' ${hash(SCRIPT)}; style-src 'self' ${hash(STYLE)}`,
    );
    expect(csp).not.toMatch(/unsafe-/);
  });

  it('an entry that matches two different blocks fails the build and names both pages', () => {
    write('index.html', page(listed));
    write('items/index.html', page(`<script>boot(); more();</script><style>${STYLE}</style>`));
    expect(() => buildServerConfig(dist, allowed, contract)).toThrow(
      /(index\.html and items[/\\]index\.html|items[/\\]index\.html and index\.html): the listed script "boot" matches two different blocks/,
    );
  });

  it('the two files differ only in the reporting directive', () => {
    write('index.html', page(listed));
    const { plain, reporting } = buildServerConfig(dist, allowed, contract);
    expect(cspOf(reporting)).toBe(`${cspOf(plain)}; report-uri ${CSP_REPORT_PATH}`);
    expect(cspOf(plain)).not.toContain('report-uri');
    const back = JSON.stringify(reporting).replaceAll(`; report-uri ${CSP_REPORT_PATH}`, '');
    expect(back).toBe(JSON.stringify(plain));
  });

  it('puts each header and cache value on the right route, 404 included', () => {
    write('index.html', page(listed));
    const srv = server(buildServerConfig(dist, allowed, contract).plain);
    const [, html, hashed, headers] = srv.routes;
    expect(hashed?.match).toEqual([{ path: ['/_astro/*'] }]);
    expect(html?.match).toEqual([{ not: hashed?.match?.map((m) => ({ path: m.path })) }]);
    expect(cacheOf(html)).toEqual(['no-cache']);
    expect(cacheOf(hashed)).toEqual(['public, immutable']);
    const set = headers?.handle[0]?.response;
    expect(set?.deferred).toBe(true);
    expect(set?.set['Referrer-Policy']).toEqual(['no-referrer']);
    expect(set?.set['X-Frame-Options']).toEqual(['DENY']);
    expect(Object.keys(set?.set ?? {}).map((n) => n.toLowerCase())).not.toContain(
      'strict-transport-security',
    );
    const [first, ...others] = srv.errors.routes[0]?.handle[0]?.routes[0]?.handle ?? [];
    expect(first).toEqual(headers?.handle[0]);
    expect(others).toEqual([
      { handler: 'headers', response: { set: { 'Cache-Control': ['no-store'] } } },
    ]);
  });

  it('has no storage to clean: the server holds no certificate and writes nothing', () => {
    write('index.html', page(listed));
    const { plain, reporting } = buildServerConfig(dist, allowed, contract, { root: '/srv' });
    for (const config of [plain, reporting]) {
      const apps = (config as { apps: { tls?: unknown } }).apps;
      expect(apps.tls).toEqual({ disable_storage_clean: true });
    }
  });

  it('listens on the port in the PORT variable, not on a number', () => {
    write('index.html', page(listed));
    const srv = server(buildServerConfig(dist, allowed, contract, { root: '/srv' }).plain);
    expect(srv.listen).toEqual([':{env.PORT}']);
    expect(srv.routes[0]?.handle[0]).toEqual({ handler: 'vars', root: '/srv' });
  });

  it.each([
    ['a script-src in another case', { 'Script-Src': "'unsafe-inline'" }],
    ['a script-src-elem', { 'script-src-elem': "'self' 'unsafe-inline'" }],
    ['a style-src-attr', { 'STYLE-SRC-ATTR': "'self'" }],
    [
      'a second directive hidden in a value',
      { 'default-src': "'self'; script-src 'unsafe-inline'" },
    ],
    ['a nonce', { 'img-src': "'nonce-abc'" }],
    ['strict-dynamic', { 'connect-src': "'strict-dynamic'" }],
    ['an unsafe keyword', { 'img-src': "'unsafe-eval'" }],
    ['a placeholder in a csp value', { 'img-src': '{http.request.uri.query.i}' }],
  ])('refuses a contract with %s', (_name, csp) => {
    write('index.html', page(listed));
    expect(() => buildServerConfig(dist, allowed, withContract(csp))).toThrow(/the contract/);
  });

  it('refuses a contract with a placeholder in a header value', () => {
    write('index.html', page(listed));
    const bad = { ...contract, headers: { 'Referrer-Policy': '{env.HOME}' } };
    expect(() => buildServerConfig(dist, allowed, bad)).toThrow(/the contract/);
  });

  it('writes no placeholder into any header value, only the listen address', () => {
    write('index.html', page(listed));
    const { plain, reporting } = buildServerConfig(dist, allowed, contract);
    for (const config of [plain, reporting]) {
      const srv = server(config);
      const values = [...srv.routes, ...(srv.errors.routes[0]?.handle[0]?.routes ?? [])]
        .flatMap((r) => r.handle.flatMap((h) => Object.values(h.response?.set ?? {})))
        .flat();
      expect(values.length).toBeGreaterThan(8);
      expect(values.filter((v) => /[{}]/.test(v))).toEqual([]);
      expect(srv.listen).toEqual([':{env.PORT}']);
    }
  });

  it('checks the finished policy for a repeated directive, in any case', () => {
    write('index.html', page(listed));
    const twice = withContract({ 'default-src': "'self'", 'Default-Src': "'none'" });
    expect(() => buildServerConfig(dist, allowed, twice)).toThrow(/names default-src twice/);
  });

  it('refuses a contract that sets the CSP or HSTS itself', () => {
    write('index.html', page(listed));
    const bad = { ...contract, headers: { 'Strict-Transport-Security': 'max-age=1' } };
    expect(() => buildServerConfig(dist, allowed, bad)).toThrow(/HSTS/);
  });

  it('an entry without a reason fails the build', () => {
    write('index.html', page(listed));
    const bad = [{ ...allowed[0]!, reason: '' }, allowed[1]!];
    expect(() => buildServerConfig(dist, bad, contract)).toThrow(/"reason" is missing/);
  });
});

describe('parseContract', () => {
  it('reads the keys of the real contract file shape', () => {
    const text = [
      '# comment',
      'headers:',
      '  Referrer-Policy: no-referrer',
      '  Permissions-Policy: geolocation=(), camera=()',
      'csp:',
      `  default-src: "'self'"`,
      'cache:',
      '  hashed: public, max-age=1, immutable',
    ].join('\n');
    expect(parseContract(text)).toEqual({
      headers: {
        'Referrer-Policy': 'no-referrer',
        'Permissions-Policy': 'geolocation=(), camera=()',
      },
      csp: { 'default-src': "'self'" },
      cache: { hashed: 'public, max-age=1, immutable' },
    });
  });

  it('reads the contract file in tests/contracts', () => {
    const file = path.resolve(import.meta.dirname, '../../tests/contracts/frontend.yaml');
    const real = parseContract(readFileSync(file, 'utf8'));
    expect(real.headers['Referrer-Policy']).toBe('no-referrer');
    expect(real.csp['default-src']).toBe("'self'");
    expect(real.cache.not_found).toContain('no-store');
  });

  it('refuses what it does not read', () => {
    expect(() => parseContract('a:\n  b:\n    c: d')).toThrow(/line 2/);
    expect(() => parseContract('a:\n  b: [x]')).toThrow(/unsupported/);
  });
});
