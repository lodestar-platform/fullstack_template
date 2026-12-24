export const rehypeDiagramSize = () => (tree) => {
  const walk = (n) => { if (n.tagName === 'svg' && String(n.properties?.id ?? '').startsWith('mermaid')) { const w = Number.parseFloat(n.properties.width); if (w) n.properties.style = `${n.properties.style ?? ''};min-width:${Math.round(w * (w < 480 ? 0.76 : 0.8))}px`; } else n.children?.forEach(walk); };
  walk(tree);
};
