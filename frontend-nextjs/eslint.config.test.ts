/**
 * The zod import rule: `zod` may be imported only by `lib/zod-config.ts`.
 *
 * @remarks
 * Runs the rule's own config blocks through a minimal ESLint (TypeScript parser, no project
 * service, no other plugin), so the result depends only on those blocks: not on the working tree,
 * build output or the cost of loading the full config. A separate case checks that the real
 * config contains the very same blocks.
 *
 * @packageDocumentation
 */

import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';

import { ESLint } from 'eslint';
import tseslint from 'typescript-eslint';
import { describe, expect, it } from 'vitest';

import fullConfig, { zodBlock, zodConfigBlock } from './eslint.config.mjs';
import * as configModule from './eslint.config.mjs';

const eslint = new ESLint({
  overrideConfigFile: true,
  overrideConfig: [
    { files: ['**/*.ts'], languageOptions: { parser: tseslint.parser } },
    zodBlock,
    zodConfigBlock,
  ],
});

const lint = async (filePath: string, code: string) => {
  const [result] = await eslint.lintText(code, { filePath });
  return (result?.messages ?? []).map((m) => m.ruleId);
};

describe('no-restricted-imports for zod', () => {
  it.each(["import { z } from 'zod';", "import * as z from 'zod/v4';"])(
    'rejects %s outside lib/zod-config.ts',
    async (code) => {
      expect(await lint('features/items/lib/schemas.ts', `${code}\nexport { z };\n`)).toEqual([
        'no-restricted-imports',
      ]);
    },
  );

  it('accepts the re-export and packages that merely end in zod', async () => {
    const code =
      "import { z } from '@/lib/zod-config';\nimport { zodResolver } from '@hookform/resolvers/zod';\nexport { z, zodResolver };\n";
    expect(await lint('features/items/lib/schemas.ts', code)).toEqual([]);
  });

  it('lets lib/zod-config.ts itself import zod', async () => {
    const code = "import { z } from 'zod';\nz.config({ jitless: true });\nexport { z };\n";
    expect(await lint('lib/zod-config.ts', code)).toEqual([]);
  });

  it('is part of the real ESLint config, in this order', () => {
    const at = (block: object) => (fullConfig as object[]).indexOf(block);
    expect(at(zodBlock)).toBeGreaterThanOrEqual(0);
    expect(at(zodConfigBlock)).toBeGreaterThan(at(zodBlock));
  });
});

describe('eslint.config.d.mts', () => {
  it('declares exactly the exports of eslint.config.mjs', () => {
    const declared = readFileSync('eslint.config.d.mts', 'utf8');
    const names = [...declared.matchAll(/^export (?:const (\w+)|(default))\b/gm)].map(
      (m) => m[1] ?? 'default',
    );

    expect(names.sort()).toEqual(Object.keys(configModule).sort());
  });
});

describe('plugins that lag behind the installed ESLint major', () => {
  const require = createRequire(`${process.cwd()}/package.json`);
  const readJson = (name: string) =>
    JSON.parse(readFileSync(require.resolve(`${name}/package.json`), 'utf8')) as {
      version: string;
      peerDependencies?: Record<string, string>;
    };
  const major = Number(readJson('eslint').version.split('.')[0]);

  /** True when one `||` alternative of the range is `^N`, `N`, `N.x`, `>=M` (with any `<X…` upper bound) admitting the major N, or `*`. */
  const supports = (range: string, n: number) =>
    range
      .split('||')
      .map((alt) => alt.trim())
      .some((alt) => {
        if (alt === '*') return true;
        const atLeast = /^>=\s*(\d+)/.exec(alt);
        if (atLeast) {
          // An upper bound `<X.Y.Z` admits major X only when Y or Z is above 0 (`<6.1.0` admits 6.0.x, `<10` admits no 10).
          const below = /<\s*(\d+)(?:\.(\d+))?(?:\.(\d+))?/.exec(alt);
          const underCap =
            !below ||
            n < Number(below[1]) ||
            (n === Number(below[1]) && Number(below[2] ?? 0) + Number(below[3] ?? 0) > 0);
          return Number(atLeast[1]) <= n && underCap;
        }
        return new RegExp(`^\\^?${n}(\\.|$)`).test(alt);
      });

  const plugins = [
    { name: 'eslint-plugin-react', importName: 'reactPlugin' },
    { name: 'eslint-plugin-jsx-a11y', importName: 'a11yPlugin' },
    { name: 'eslint-plugin-import', importName: 'pluginImport' },
  ];
  const source = readFileSync('eslint.config.mjs', 'utf8');
  const workspace = readFileSync('pnpm-workspace.yaml', 'utf8');
  const isWrapped = (importName: string) => source.includes(`fixupPluginRules(${importName})`);
  const supported = (name: string) =>
    supports(readJson(name).peerDependencies?.['eslint'] ?? '', major);

  it('the support helper reads peer ranges', () => {
    expect(supports('^3 || ^4 || ^9.7', 9)).toBe(true);
    expect(supports('^3 || ^4 || ^9.7', 10)).toBe(false);
    expect(supports('^8.0.0 || ^9.0.0 || ^10.0.0', 10)).toBe(true);
    expect(supports('>=9.0.0', 10)).toBe(true);
    expect(supports('>=11', 10)).toBe(false);
    expect(supports('*', 10)).toBe(true);
    expect(supports('>=4.8.4 <6.1.0', 6)).toBe(true);
    expect(supports('>=4.8.4 <6.1.0', 7)).toBe(false);
    expect(supports('>=8 <10', 10)).toBe(false);
  });

  it('the plugins without ESLint 10 in their peer range are wrapped with fixupPluginRules', () => {
    const lagging = plugins.filter((p) => !supported(p.name));
    for (const p of lagging) expect(isWrapped(p.importName), p.name).toBe(true);

    const allowed = [...workspace.matchAll(/^ {4}([\w-]+)>eslint:/gm)].map((m) => m[1]);
    expect(allowed.sort()).toEqual(lagging.map((p) => p.name).sort());
  });

  it('a plugin whose peer range includes the installed ESLint major is not wrapped', () => {
    for (const p of plugins.filter((q) => supported(q.name))) {
      expect(isWrapped(p.importName), p.name).toBe(false);
    }
  });
});
