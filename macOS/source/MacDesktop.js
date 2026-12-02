// Loaded in the bundled desktop shell only. School pages use a separate WKWebView.
const macHost = window.webkit.messageHandlers.campus;
window.chrome = {webview: {
  postMessage: msg => macHost.postMessage(msg),
  addEventListener: () => {}
}};

// Earlier Sonoma releases support the prefixed glass filter but predate light-dark().
document.addEventListener('DOMContentLoaded', () => {
  const nativeColors = CSS.supports('color', 'light-dark(white, black)');
  const colors = matchMedia('(prefers-color-scheme: dark)');
  const sheets = [...document.querySelectorAll('style')].map(style => [style, style.textContent]);
  const render = () => {
    for (const [style, original] of sheets) {
      let css = original.replace(/(?<!-)backdrop-filter:\s*([^;}]+)/g, '-webkit-backdrop-filter:$1;backdrop-filter:$1');
      if (!nativeColors) {
        css = css.replace(/light-dark\(\s*((?:[^,()]|\([^()]*\))+),\s*((?:[^()]|\([^()]*\))+)\)/g,
          (_, light, dark) => colors.matches ? dark.trim() : light.trim());
      }
      if (style.textContent !== css) style.textContent = css;
    }
  };
  render();
  if (!nativeColors) colors.addEventListener('change', render);
});
