{{flutter_js}}
{{flutter_build_config}}

function removeQuantisSeoShell() {
  var el = document.getElementById('quantis-seo-shell');
  if (el && el.parentNode) {
    el.style.opacity = '0';
    el.style.transition = 'opacity 180ms ease-out';
    setTimeout(function() {
      if (el && el.parentNode) {
        el.parentNode.removeChild(el);
      }
    }, 180);
  }
}

window.addEventListener('flutter-first-frame', removeQuantisSeoShell, { once: true });

_flutter.loader.load({
  onEntrypointLoaded: async function(engineInitializer) {
    const appRunner = await engineInitializer.initializeEngine();
    await appRunner.runApp();
    setTimeout(removeQuantisSeoShell, 1800);
  }
});
