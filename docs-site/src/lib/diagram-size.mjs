// The narrowest a drawing may get before it scrolls. 630 px is the text column of a small laptop: a drawing just over it shrinks to fit.
const least = (w) => { const px = Math.round(w * (w < 480 ? 0.76 : 0.8)); return px > 630 && px < 700 ? 630 : px; };
export const rehypeDiagramSize = () => (tree) => {
  const walk = (n) => { if (n.tagName === 'svg' && String(n.properties?.id ?? '').startsWith('mermaid')) { const w = Number.parseFloat(n.properties.width); if (w) n.properties.style = `${n.properties.style ?? ''};min-width:${least(w)}px`; } else n.children?.forEach(walk); };
  walk(tree);
};
