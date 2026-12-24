// Rehype plugin, run before rehype-mermaid: each ```mermaid block becomes a light and a dark copy, each
// rendered at build time to inline SVG; src/styles/custom.css shows the one that matches the site's theme.
const font = { fontFamily: 'Red Hat Text, sans-serif', fontSize: '16px' };
const THEMES = {
  light: { ...font, primaryColor: '#ffffff', primaryBorderColor: '#1b55a5', primaryTextColor: '#111b36', lineColor: '#1b55a5', textColor: '#111b36', edgeLabelBackground: '#f6f8fc', clusterBkg: '#eaf1fc', clusterBorder: '#c6cfe0', titleColor: '#111b36' },
  dark: { ...font, primaryColor: '#1b2747', primaryBorderColor: '#5ed3e6', primaryTextColor: '#eef2fb', lineColor: '#5ed3e6', textColor: '#eef2fb', edgeLabelBackground: '#121d3c', clusterBkg: '#0f1936', clusterBorder: '#34436d', titleColor: '#eef2fb' },
};
const init = (themeVariables) => JSON.stringify({ theme: 'base', themeVariables, flowchart: { useMaxWidth: false, nodeSpacing: 28, rankSpacing: 38, padding: 12 } });

export function rehypeMermaidThemes() {
  const visit = (node) => {
    node.children?.forEach((child, i) => {
      const code = child.tagName === 'pre' && child.children?.[0];
      if (code?.tagName === 'code' && code.properties?.className?.includes('language-mermaid')) {
        const source = code.children.map((c) => c.value ?? '').join('');
        node.children[i] = {
          type: 'element',
          tagName: 'div',
          properties: { className: ['diagram'] },
          children: Object.entries(THEMES).map(([mode, theme]) => ({
            type: 'element',
            tagName: 'div',
            properties: { className: [`diagram-${mode}`] },
            children: [{
              ...child,
              children: [{ ...code, children: [{ type: 'text', value: `%%{init: ${init(theme)}}%%\n${source.replace(/^flowchart LR/m, "flowchart TB")}` }] }],
            }],
          })),
        };
      } else visit(child);
    });
  };
  return visit;
}
