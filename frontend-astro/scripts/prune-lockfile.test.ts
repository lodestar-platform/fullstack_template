// @vitest-environment node
/**
 * The lockfile pruning step: what it keeps, and that it fails on what it cannot follow.
 *
 * @packageDocumentation
 */

import { readdirSync, readFileSync } from 'node:fs';
import path from 'node:path';

import { describe, expect, it } from 'vitest';

import { LEAF_ONLY, pruneLockfile } from './prune-lockfile.mjs';

const lock = (parts: { root?: string; packages?: string; snapshots?: string; version?: string }) =>
  [
    `lockfileVersion: '${parts.version ?? '9.0'}'`,
    '',
    'settings:',
    '  autoInstallPeers: true',
    '',
    'importers:',
    '',
    '  .:',
    parts.root ??
      [
        '    dependencies:',
        '      astro:',
        '        specifier: ^7.0.0',
        '        version: 7.0.0',
        "      '@scope/lib':",
        '        specifier: ^1.0.0',
        '        version: 1.0.0(react@19.0.0)',
        '      react:',
        '        specifier: ^19.0.0',
        '        version: 19.0.0',
        '    devDependencies:',
        '      vitest:',
        '        specifier: ^5.0.0',
        '        version: 5.0.0',
      ].join('\n'),
    '',
    'packages:',
    '',
    parts.packages ??
      [
        "  '@scope/lib@1.0.0':",
        '    resolution: {integrity: sha512-a}',
        '',
        '  astro@7.0.0:',
        '    resolution: {integrity: sha512-b}',
        '',
        '  loose-envify@1.4.0:',
        '    resolution: {integrity: sha512-c}',
        '',
        '  react@19.0.0:',
        '    resolution: {integrity: sha512-d}',
        '',
        '  vitest@5.0.0:',
        '    resolution: {integrity: sha512-e}',
      ].join('\n'),
    '',
    'snapshots:',
    '',
    parts.snapshots ??
      [
        "  '@scope/lib@1.0.0(react@19.0.0)':",
        '    dependencies:',
        '      loose-envify: 1.4.0',
        '      react: 19.0.0',
        '',
        '  astro@7.0.0: {}',
        '',
        '  loose-envify@1.4.0: {}',
        '',
        '  react@19.0.0: {}',
        '',
        '  vitest@5.0.0: {}',
      ].join('\n'),
    '',
  ].join('\n');

const keys = (text: string, section: string) => {
  const lines = text.split('\n');
  const from = lines.indexOf(`${section}:`);
  const rest = lines.slice(from + 1);
  const end = rest.findIndex((line) => /^[a-z]/.test(line));
  return (end < 0 ? rest : rest.slice(0, end))
    .filter((line) => /^ {2}\S/.test(line))
    .map((line) => line.replace(/^ {2}'?/, '').replace(/'?:.*$/, ''));
};

describe('pruneLockfile', () => {
  it('keeps what the dependencies reach and drops the dev group', () => {
    const { text, kept } = pruneLockfile(lock({}), []);
    expect(kept).toEqual(['@scope/lib@1.0.0', 'astro@7.0.0', 'loose-envify@1.4.0', 'react@19.0.0']);
    expect(keys(text, 'packages')).toEqual(kept);
    expect(keys(text, 'snapshots')).toEqual(['@scope/lib@1.0.0(react@19.0.0)', ...kept.slice(1)]);
    expect(text).not.toContain('devDependencies');
    expect(text).not.toContain('vitest');
    expect(text).toContain('lockfileVersion');
    expect(text).toContain('settings:');
  });

  it('follows optional dependencies and an npm: alias', () => {
    const snapshots = [
      '  a@1.0.0:',
      '    dependencies:',
      '      b: npm:real-b@2.0.0',
      '    optionalDependencies:',
      '      c: 3.0.0',
      '',
      '  c@3.0.0: {}',
      '',
      '  real-b@2.0.0: {}',
    ].join('\n');
    const packages = ['a@1.0.0', 'c@3.0.0', 'real-b@2.0.0']
      .map((k) => `  ${k}:\n    resolution: {integrity: sha512-x}`)
      .join('\n\n');
    const root = [
      '    dependencies:',
      '      a:',
      '        specifier: ^1',
      '        version: 1.0.0',
    ].join('\n');
    const { kept } = pruneLockfile(lock({ root, packages, snapshots }), []);
    expect(kept).toEqual(['a@1.0.0', 'c@3.0.0', 'real-b@2.0.0']);
  });

  it('fails on a dependency that has no snapshot', () => {
    const snapshots = '  react@19.0.0: {}';
    expect(() => pruneLockfile(lock({ snapshots }), ['astro'])).toThrow(/@scope\/lib@1.0.0/);
  });

  it('fails on a snapshot without its package record', () => {
    const packages = ['  react@19.0.0:', '    resolution: {integrity: sha512-d}'].join('\n');
    expect(() => pruneLockfile(lock({ packages }), ['astro'])).toThrow(/@scope\/lib@1\.0\.0/);
  });

  it('fails on a link, a file or a git dependency', () => {
    for (const value of ['link:../x', 'file:x.tgz', 'github.com/a/b/abc']) {
      const snapshots = `  react@19.0.0:\n    dependencies:\n      x: ${value}\n`;
      const root = [
        '    dependencies:',
        '      react:',
        '        specifier: x',
        '        version: 19.0.0',
      ].join('\n');
      expect(() => pruneLockfile(lock({ root, snapshots }), [])).toThrow(/x/);
    }
  });

  it('fails on a second importer, another lockfile version and a stale build-only name', () => {
    const second = lock({}).replace('packages:', '  other:\n    dependencies: {}\n\npackages:');
    expect(() => pruneLockfile(second, ['astro'])).toThrow(/importer/);
    expect(() => pruneLockfile(lock({ version: '6.0' }), ['astro'])).toThrow(/lockfileVersion/);
    expect(() => pruneLockfile(lock({}), ['astro', 'gone'])).toThrow(/gone/);
  });

  it('keeps a leaf package as a record without its tree', () => {
    const snapshots = [
      "  '@scope/lib@1.0.0(react@19.0.0)':",
      '    dependencies:',
      '      react: 19.0.0',
      '',
      '  astro@7.0.0:',
      '    dependencies:',
      '      loose-envify: 1.4.0',
      '',
      '  loose-envify@1.4.0: {}',
      '',
      '  react@19.0.0: {}',
    ].join('\n');
    const { text, kept } = pruneLockfile(lock({ snapshots }), ['astro']);
    expect(kept).toEqual(['@scope/lib@1.0.0', 'astro@7.0.0', 'react@19.0.0']);
    expect(text).toContain('  astro@7.0.0: {}');
    expect(text).not.toContain('loose-envify');
  });

  it('fails when there is no dependency', () => {
    const root =
      '    devDependencies:\n      vitest:\n        specifier: ^5\n        version: 5.0.0';
    expect(() => pruneLockfile(lock({ root }), [])).toThrow(/nothing/);
  });
});

describe('the committed lockfile', () => {
  const text = readFileSync(path.resolve(import.meta.dirname, '../pnpm-lock.yaml'), 'utf8');

  it('prunes to the dependencies the pages carry, with no build tool', () => {
    const { kept } = pruneLockfile(text, LEAF_ONLY);
    const names = kept.map((key) => key.replace(/@[^@]+$/, ''));
    expect(names).toEqual(
      expect.arrayContaining([
        'react',
        'react-dom',
        'zod',
        '@hookform/resolvers',
        'astro',
        '@astrojs/react',
      ]),
    );
    for (const tool of ['vite', 'vitest', 'eslint', 'typescript', 'rollup']) {
      expect(names).not.toContain(tool);
    }
    expect(kept.length).toBeLessThan(40);
  });

  it('names only direct dependencies in LEAF_ONLY', () => {
    expect(() => pruneLockfile(text, [...LEAF_ONLY, 'not-a-dependency'])).toThrow(
      /not-a-dependency/,
    );
  });
});

describe('what the pages import', () => {
  const src = path.resolve(import.meta.dirname, '../src');
  const files = (dir: string): string[] =>
    readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) return entry.name === 'test' ? [] : files(full);
      return /\.(ts|tsx|astro)$/.test(entry.name) && !/\.(test|d)\./.test(entry.name) ? [full] : [];
    });
  const specifiers = (text: string) =>
    [...text.matchAll(/(?:\bfrom\s+|\bimport\s+|\bimport\()\s*['"]([^'"]+)['"]/g)].map(
      (m) => m[1] ?? '',
    );
  const packageOf = (spec: string) => {
    const [first = '', second = ''] = spec.split('/');
    return first.startsWith('@') ? `${first}/${second}` : first.replace(/:.*$/, '');
  };

  it('are all dependencies, so the lockfile for the SBOM holds them', () => {
    const manifest = JSON.parse(
      readFileSync(path.resolve(import.meta.dirname, '../package.json'), 'utf8'),
    ) as { dependencies: Record<string, string> };
    const found = new Set<string>();
    for (const file of files(src)) {
      for (const spec of specifiers(readFileSync(file, 'utf8'))) {
        if (!spec.startsWith('.') && !spec.startsWith('@/') && !spec.startsWith('node:')) {
          found.add(packageOf(spec));
        }
      }
    }
    expect(found.size).toBeGreaterThan(3);
    expect([...found].filter((name) => !(name in manifest.dependencies))).toEqual([]);
  });
});
