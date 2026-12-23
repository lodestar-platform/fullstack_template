import react from '@astrojs/react';
import tailwindcss from '@tailwindcss/vite';
import { defineConfig } from 'astro/config';

// A static site: `astro build` writes dist/. Nothing is inlined by choice (styles and small assets stay in files),
// so the pages carry only the blocks listed in inline-allowed.json, and scripts/server-config.mjs hashes those.
export default defineConfig({
  output: 'static',
  integrations: [react()],
  build: { inlineStylesheets: 'never' },
  devToolbar: { enabled: false },
  vite: { plugins: [tailwindcss()], build: { assetsInlineLimit: 0 } },
});
