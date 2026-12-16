// Umami events for plugins.viviplayer.app (Umami is loaded by the tag in <head>; visitors with
// Do Not Track are not counted, because the tag keeps data-do-not-track="true"). Every call is a
// no-op when window.umami is missing, e.g. when an ad blocker stops the script.
//   plugin-view      {plugin, kind}            a plugin page was opened
//   plugin-open      {plugin}                  "Open in Vivi" (vivi://plugin/<id>) clicked
//   plugin-download  {plugin}                  plugin zip downloaded
//   plugin-card      {plugin, source}          a card or Featured pill on the catalog clicked
//   install-copy     {method}                  the Vivi install command copied (if a copy button exists)
//   outbound         {to, url}                 links to viviplayer.app and GitHub
(() => {
  const track = (name, data) => {
    try {
      if (window.umami && typeof window.umami.track === 'function') window.umami.track(name, data);
    } catch {
      // Analytics must never break a click.
    }
  };

  const pluginPage = location.pathname.match(/\/p\/([^/]+)\/?/);
  const plugin = pluginPage ? decodeURIComponent(pluginPage[1]) : '';
  if (plugin) {
    const send = () => track('plugin-view', { plugin });
    // The Umami script is deferred; give it a moment if it has not defined window.umami yet.
    if (window.umami) send(); else addEventListener('load', () => setTimeout(send, 300));
  }

  document.addEventListener('click', (event) => {
    const target = event.target instanceof Element ? event.target : null;
    if (!target) return;
    const copy = target.closest('button.copy');
    if (copy) {
      const code = copy.nextElementSibling ? copy.nextElementSibling.textContent : '';
      track('install-copy', { method: code.includes('install.sh') ? 'install.sh' : 'other' });
      return;
    }
    const link = target.closest('a[href]');
    if (!link) return;
    const href = link.getAttribute('href') || '';
    if (href.startsWith('vivi://plugin/')) {
      track('plugin-open', { plugin: plugin || href.split('/').pop() });
      return;
    }
    let url;
    try { url = new URL(link.href); } catch { return; }
    if (/\/releases\/download\/plugin-/.test(url.pathname)) {
      const m = url.pathname.match(/plugin-(.+?)-v[^/]+\//);
      track('plugin-download', { plugin: plugin || (m ? m[1] : '') });
      return;
    }
    if (url.origin === location.origin && /\/p\/[^/]+\/?$/.test(url.pathname) && !plugin) {
      const id = url.pathname.match(/\/p\/([^/]+)/)[1];
      track('plugin-card', { plugin: id, source: link.classList.contains('fpill') ? 'featured' : 'grid' });
      return;
    }
    if (url.hostname === 'viviplayer.app') {
      track('outbound', { to: 'viviplayer', url: url.pathname });
    } else if (url.hostname === 'github.com') {
      track('outbound', { to: 'github', url: url.pathname });
    }
  }, true);
})();
