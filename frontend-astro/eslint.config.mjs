// eslint.config.mjs
import { fixupPluginRules } from '@eslint/compat';
import astro from 'eslint-plugin-astro';
import a11yPlugin from 'eslint-plugin-jsx-a11y';
import reactHooks from 'eslint-plugin-react-hooks';
import { defineConfig } from 'eslint/config';
import tseslint from 'typescript-eslint';

// ESLint 10 removed rule-context methods that eslint-plugin-jsx-a11y still calls, so it runs through ESLint's own shim.
// Remove the wrap (and its peerDependencyRules entry in pnpm-workspace.yaml) when the plugin supports ESLint 10.
const a11y = fixupPluginRules(a11yPlugin);

const tsBlock = {
  files: ['**/*.{ts,tsx}'],
  plugins: { '@typescript-eslint': tseslint.plugin, 'react-hooks': reactHooks, 'jsx-a11y': a11y },
  languageOptions: {
    parser: tseslint.parser,
    parserOptions: { project: './tsconfig.json' },
  },
  rules: {
    ...reactHooks.configs.flat.recommended.rules,
    ...(a11yPlugin.configs.recommended?.rules ?? {}),
    '@typescript-eslint/no-explicit-any': 'error',
    '@typescript-eslint/no-unused-vars': [
      'warn',
      { argsIgnorePattern: '^_', varsIgnorePattern: '^(_|React$)' },
    ],
    '@typescript-eslint/array-type': ['error', { default: 'array-simple' }],
    '@typescript-eslint/consistent-type-definitions': ['error', 'type'],
    'no-console': ['warn', { allow: ['warn', 'error', 'info', 'debug'] }],
    'prefer-const': 'error',
  },
};

// The type-aware rules skip the tests, which mock freely.
const typedBlock = {
  files: ['**/*.{ts,tsx}'],
  ignores: ['**/*.test.{ts,tsx}', 'src/test/**', 'e2e/**'],
  rules: {
    '@typescript-eslint/no-floating-promises': 'error',
    '@typescript-eslint/no-misused-promises': 'error',
    '@typescript-eslint/await-thenable': 'error',
  },
};

// zod only through lib/zod-config.ts (it sets `jitless` before any schema exists).
const zodBlock = {
  files: ['**/*.{ts,tsx}'],
  rules: {
    'no-restricted-imports': [
      'error',
      {
        patterns: [
          {
            regex: '^zod(/|$)',
            message: "Import { z } from '@/lib/zod-config': it sets zod's jitless option first.",
          },
        ],
      },
    ],
  },
};
const zodConfigBlock = {
  files: ['src/lib/zod-config.ts'],
  rules: { 'no-restricted-imports': 'off' },
};

export default defineConfig([
  {
    ignores: [
      'dist/**',
      '.astro/**',
      'node_modules/**',
      'eslint.config.*',
      'test-results/**',
      'playwright-report/**',
      'src/lib/api/types.gen.d.ts',
    ],
  },
  tsBlock,
  typedBlock,
  ...astro.configs['flat/recommended'],
  ...astro.configs['flat/jsx-a11y-recommended'],
  zodBlock,
  zodConfigBlock,
]);
