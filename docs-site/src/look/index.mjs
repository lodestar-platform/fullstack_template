// The shared look as a local Starlight plugin: styles, the replaced components, tables that scroll by keyboard,
// and a link preview card per page.
// Options: name and home of the brand, sites: [{ label, href, current }], links: [{ label, href }] for the footer,
// mark: false for a brand without the star. parts, for a site made of parts: [{ id, name, state, does, words, home,
// logo }]; state is built, now or planned, and logo is the address of its picture.
import { fileURLToPath } from 'node:url';

import cards from './cards.mjs';
const here = (f) => fileURLToPath(new URL(f, import.meta.url));
export default function look(options) {
  return { name: 'look', hooks: { 'config:setup'({ config, updateConfig, addIntegration }) {
    updateConfig({
      customCss: [here('./look.css'), ...(config.customCss ?? [])],
      components: { Head: here('./Head.astro'), Header: here('./Header.astro'), PageTitle: here('./PageTitle.astro'), Footer: here('./Footer.astro'), Sidebar: here('./Sidebar.astro'), MarkdownContent: here('./MarkdownContent.astro'), ...config.components },
      expressiveCode: { themes: ['starlight-dark', 'github-light-default'], useStarlightUiThemeColors: true, defaultProps: { overridesByLang: { 'bash,sh,shell,shellsession,console,zsh': { frame: 'none' } } }, styleOverrides: { borderRadius: '0.6rem', borderColor: 'var(--ls-line)', codeBackground: 'var(--ls-panel)', codeFontSize: '0.875rem', uiFontFamily: 'var(--sl-font)', codeFontFamily: 'var(--sl-font-mono)', frames: { shadowColor: 'transparent', editorTabBarBackground: 'var(--ls-panel)', terminalBackground: 'var(--ls-panel)', terminalTitlebarBackground: 'var(--ls-panel)', editorActiveTabBackground: 'var(--ls-panel)', terminalTitlebarBorderBottomColor: 'var(--ls-line)', editorTabBarBorderBottomColor: 'var(--ls-line)', editorActiveTabIndicatorTopColor: 'var(--ls-rule)', editorActiveTabIndicatorBottomColor: 'transparent' } } },
    });
    addIntegration(cards(options));
    addIntegration({ name: 'look-options', hooks: { 'astro:config:setup'({ updateConfig: update }) {
      const id = 'virtual:look';
      update({ vite: { plugins: [{ name: id, resolveId: (x) => (x === id ? `\0${id}` : undefined), load: (x) => (x === `\0${id}` ? `export default ${JSON.stringify({ parts: [], ...options })}` : undefined) }] } });
    } } });
  } } };
}
