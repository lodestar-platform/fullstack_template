/**
 * Writes the static server's configuration from the built pages.
 *
 * It reads every page in dist/ with an HTML parser, checks each inline script and style against the
 * named list in inline-allowed.json, and puts the hash of every listed block into the
 * Content-Security-Policy header. A block outside the list, a listed block no page uses, a style
 * attribute or an event handler attribute fails the build. The header values come from
 * tests/contracts/frontend.yaml. Two files are written to server-config/, one without and one with
 * `report-uri`, because the runtime image has no shell to change them at start.
 *
 * @packageDocumentation
 */

import { createHash } from 'node:crypto';
import { mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

import { parse } from 'parse5';

/** Where the backend takes CSP violation reports (the same path the other frontend reports to). */
export const CSP_REPORT_PATH = '/api/v1/csp-report';
/** Astro's folder of hashed files. */
const ASSETS_DIR = '_astro';
/** The site's folder in the image. The port is not here: the server reads `PORT` (the chart's frontend port). */
const DEFAULT_ROOT = '/site';

const KINDS = ['script', 'style'];

/**
 * Reads the contract: top-level names with `key: value` lines two spaces in. It refuses anything else
 * instead of guessing, so a richer file fails loudly (no YAML package is a dependency of this site).
 */
export function parseContract(text) {
  const out = {};
  let section = null;
  for (const [i, line] of text.split('\n').entries()) {
    if (line.trim() === '' || line.startsWith('#')) continue;
    const top = /^([a-z_]+):$/.exec(line);
    if (top) {
      section = out[top[1]] = {};
      continue;
    }
    const item = /^ {2}([A-Za-z0-9_-]+): (.+)$/.exec(line);
    if (!item || section === null)
      throw new Error(`contract line ${i + 1}: not a plain key and value`);
    let value = item[2].trim();
    if (value.startsWith('"')) {
      if (!/^"[^"\\]*"$/.test(value))
        throw new Error(`contract line ${i + 1}: unsupported quoting`);
      value = value.slice(1, -1);
    } else if (/^['[{&*!|>]/.test(value) || value.includes(' #')) {
      throw new Error(`contract line ${i + 1}: unsupported value`);
    }
    section[item[1]] = value;
  }
  return out;
}

function htmlFiles(dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((e) =>
    e.isDirectory()
      ? htmlFiles(path.join(dir, e.name))
      : e.name.endsWith('.html')
        ? [path.join(dir, e.name)]
        : [],
  );
}

const textOf = (node) =>
  node.childNodes
    .filter((c) => c.nodeName === '#text')
    .map((c) => c.value)
    .join('');

/** Every inline block, and every attribute CSP could not hash, in one page. */
function scanPage(html, page) {
  const blocks = [];
  const problems = [];
  // Scripting off, so the content of <noscript> is parsed as elements and checked too.
  const walk = (node) => {
    for (const a of node.attrs ?? []) {
      if (a.name === 'style' || a.name.startsWith('on')) {
        problems.push(
          `${page}: <${node.nodeName}> has a ${a.name} attribute, which CSP cannot hash`,
        );
      }
    }
    const inlineScript = node.nodeName === 'script' && !node.attrs.some((a) => a.name === 'src');
    if (inlineScript || node.nodeName === 'style') {
      blocks.push({ kind: node.nodeName, text: textOf(node), page });
    }
    for (const child of [...(node.childNodes ?? []), ...(node.content ? [node.content] : [])]) {
      walk(child);
    }
  };
  walk(parse(html, { scriptingEnabled: false }));
  return { blocks, problems };
}

const sha256 = (text) => `'sha256-${createHash('sha256').update(text, 'utf8').digest('base64')}'`;

function checkAllowed(allowed) {
  const problems = [];
  for (const [i, e] of allowed.entries()) {
    for (const key of ['name', 'contains', 'reason']) {
      if (typeof e[key] !== 'string' || e[key] === '') {
        problems.push(`inline-allowed.json entry ${i + 1}: "${key}" is missing`);
      }
    }
    if (!KINDS.includes(e.kind)) {
      problems.push(`inline-allowed.json entry ${i + 1}: "kind" is not script or style`);
    }
  }
  return problems;
}

function checkContract(contract) {
  for (const section of ['headers', 'csp', 'cache']) {
    if (!contract[section]) throw new Error(`the contract has no "${section}"`);
  }
  for (const key of ['hashed', 'html', 'not_found']) {
    if (!contract.cache[key]) throw new Error(`the contract has no cache.${key}`);
  }
  for (const [name, value] of [
    ...Object.entries(contract.headers),
    ...Object.entries(contract.cache),
  ]) {
    if (/[{}]/.test(value)) {
      throw new Error(
        `the contract's value for ${name} holds a placeholder (the server expands { and })`,
      );
    }
  }
  for (const [name, value] of Object.entries(contract.csp)) {
    if (/^(script|style)-src(-elem|-attr)?$/i.test(name)) {
      throw new Error(`the contract must leave ${name} to the build`);
    }
    if (/[{}]/.test(value)) {
      throw new Error(
        `the contract's csp.${name} holds a placeholder (the server expands { and })`,
      );
    }
    if (/[;,]|'unsafe-|'nonce-|'strict-dynamic'/i.test(value)) {
      throw new Error(
        `the contract's csp.${name} holds a ; or , or a keyword the build never allows`,
      );
    }
  }
  if (
    Object.keys(contract.headers).some((n) =>
      /^(content-security-policy|strict-transport-security)$/i.test(n),
    )
  ) {
    throw new Error('the contract must not set the CSP (the build does) or HSTS (the edge does)');
  }
}

/** The CSP header: the contract's directives, then the two the build owns. */
function policy(contract, hashes) {
  const own = (kind) => ["'self'", ...hashes[kind]].join(' ');
  return [
    ...Object.entries(contract.csp).map(([k, v]) => `${k} ${v}`),
    `script-src ${own('script')}`,
    `style-src ${own('style')}`,
  ].join('; ');
}

/** The last check on the finished policy: no `unsafe-`, and every directive once. */
function assertPolicy(csp) {
  if (/[{}]/.test(csp)) throw new Error('the policy holds a placeholder');
  if (csp.includes('unsafe-')) throw new Error('the policy holds an unsafe- keyword');
  const names = csp.split(';').map((d) => d.trim().split(/\s+/)[0].toLowerCase());
  const twice = names.filter((n, i) => names.indexOf(n) !== i);
  if (twice.length > 0) throw new Error(`the policy names ${[...new Set(twice)].join(', ')} twice`);
}

/** The server expands `{...}` in a header value, so none may reach the file. */
function literal(value) {
  if (/[{}]/.test(value)) throw new Error(`a header value holds a placeholder: ${value}`);
  return value;
}

const setHeader = (name, value) => ({
  handler: 'headers',
  response: { set: { [name]: [literal(value)] } },
});

/** Caddy's JSON for the site: the same headers on every answer, 404 included. */
function caddyConfig(csp, contract, { root }) {
  const answerHeaders = {
    'Content-Security-Policy': [literal(csp)],
    ...Object.fromEntries(Object.entries(contract.headers).map(([k, v]) => [k, [literal(v)]])),
  };
  const headers = {
    handler: 'headers',
    response: { deferred: true, delete: ['Server'], set: answerHeaders },
  };
  const assets = [`/${ASSETS_DIR}/*`];
  return {
    admin: { disabled: true, config: { persist: false } },
    apps: {
      // TLS ends at the edge and the server has no certificate: nothing to clean up, and the clean-up job writes a
      // lock file into the storage folder, which a read-only root does not have.
      tls: { disable_storage_clean: true },
      http: {
        grace_period: 20000000000,
        servers: {
          srv0: {
            listen: [':{env.PORT}'],
            routes: [
              { handle: [{ handler: 'vars', root }] },
              {
                match: [{ not: [{ path: assets }] }],
                handle: [setHeader('Cache-Control', contract.cache.html)],
              },
              {
                match: [{ path: assets }],
                handle: [setHeader('Cache-Control', contract.cache.hashed)],
              },
              { handle: [headers] },
              { match: [{ path: ['*/.*'] }], handle: [{ handler: 'error', status_code: 404 }] },
              {
                handle: [
                  {
                    handler: 'file_server',
                    precompressed: { br: {}, gzip: {} },
                    precompressed_order: ['br', 'gzip'],
                  },
                ],
              },
            ],
            errors: {
              routes: [
                {
                  handle: [
                    {
                      handler: 'subroute',
                      routes: [
                        { handle: [headers, setHeader('Cache-Control', contract.cache.not_found)] },
                        { group: 'group0', handle: [{ handler: 'rewrite', uri: '/404.html' }] },
                        { handle: [{ handler: 'file_server' }] },
                      ],
                    },
                  ],
                },
              ],
            },
            automatic_https: { disable: true },
          },
        },
      },
    },
  };
}

/**
 * Checks the pages in `distDir` against `allowed` and builds the two configurations.
 * Throws one error that lists every problem.
 */
export function buildServerConfig(distDir, allowed, contract, options = {}) {
  checkContract(contract);
  const problems = checkAllowed(allowed);
  if (problems.length > 0) throw new Error(problems.join('\n'));

  const hashes = { script: new Set(), style: new Set() };
  const used = new Map();
  for (const file of htmlFiles(distDir)) {
    const page = path.relative(distDir, file);
    const scan = scanPage(readFileSync(file, 'utf8'), page);
    problems.push(...scan.problems);
    for (const block of scan.blocks) {
      const hits = allowed.filter((e) => e.kind === block.kind && block.text.includes(e.contains));
      const shown = JSON.stringify(block.text.slice(0, 80));
      if (hits.length === 0) {
        problems.push(`${page}: an inline ${block.kind} is not in the allowed list: ${shown}`);
      } else if (hits.length > 1) {
        problems.push(
          `${page}: an inline ${block.kind} matches ${hits.map((h) => h.name).join(' and ')}`,
        );
      } else {
        const [hit] = hits;
        const seen = used.get(hit);
        if (seen && seen.text !== block.text) {
          problems.push(
            `${page} and ${seen.page}: the listed ${hit.kind} "${hit.name}" matches two different blocks`,
          );
        } else if (!seen) {
          used.set(hit, { page, text: block.text });
        }
        hashes[block.kind].add(sha256(block.text));
      }
    }
  }
  for (const e of allowed) {
    if (!used.has(e)) problems.push(`the listed ${e.kind} "${e.name}" is used by no page`);
  }
  if (problems.length > 0) throw new Error(problems.join('\n'));

  const sorted = { script: [...hashes.script].sort(), style: [...hashes.style].sort() };
  const csp = policy(contract, sorted);
  assertPolicy(csp);
  const opts = { root: options.root ?? DEFAULT_ROOT };
  return {
    plain: caddyConfig(csp, contract, opts),
    reporting: caddyConfig(`${csp}; report-uri ${CSP_REPORT_PATH}`, contract, opts),
  };
}

function main() {
  const site = path.resolve(import.meta.dirname, '..');
  const allowed = JSON.parse(readFileSync(path.join(site, 'inline-allowed.json'), 'utf8'));
  const contractFile =
    process.env['CONTRACT_FILE'] ?? path.resolve(site, '../tests/contracts/frontend.yaml');
  const contract = parseContract(readFileSync(contractFile, 'utf8'));
  const options = {};
  if (process.env['SERVER_ROOT']) options.root = process.env['SERVER_ROOT'];
  const { plain, reporting } = buildServerConfig(
    path.join(site, 'dist'),
    allowed,
    contract,
    options,
  );
  const out = path.join(site, 'server-config');
  mkdirSync(out, { recursive: true });
  writeFileSync(path.join(out, 'caddy.json'), `${JSON.stringify(plain, null, 2)}\n`);
  writeFileSync(path.join(out, 'caddy.reporting.json'), `${JSON.stringify(reporting, null, 2)}\n`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    main();
  } catch (error) {
    console.error(`server-config: ${error.message}`);
    process.exit(1);
  }
}
