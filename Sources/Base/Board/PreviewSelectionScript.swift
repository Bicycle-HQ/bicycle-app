import Foundation

/// Runs in an isolated WebKit content world. Only explicit local selections leave it.
public enum PreviewSelectionScript {
    public static let source = #"""
    (() => {
      let enabled = false, picked = null, oldOutline = '';
      function clear() {
        if (picked) picked.style.outline = oldOutline;
        picked = null;
      }
      globalThis.canvasSelectElement = value => { enabled = !!value; };
      globalThis.canvasClearSelection = () => {
        clear(); window.webkit.messageHandlers.previewSelection.postMessage({clear: 'true'});
      };
      function locator(el) {
        const parts = [];
        for (let node = el; node && node.nodeType === 1 && parts.length < 8; node = node.parentElement) {
          const tag = node.tagName.toLowerCase();
          if (node.id) { parts.unshift('#' + CSS.escape(node.id)); break; }
          let index = 1;
          for (let p = node.previousElementSibling; p; p = p.previousElementSibling) if (p.tagName === node.tagName) index++;
          parts.unshift(tag + ':nth-of-type(' + index + ')');
        }
        return parts.join(' > ').slice(0, 600);
      }
      function select(el, text) {
        if (!el || el.closest('input,textarea,select,option,[contenteditable]')) return;
        if (!text) {
          const copy = el.cloneNode(true);
          copy.querySelectorAll('input,textarea,select,option,[contenteditable]').forEach(field => field.remove());
          text = copy.textContent || '';
        }
        text = text.trim().slice(0, 1000);
        if (!text) return;
        clear(); picked = el; oldOutline = el.style.outline;
        el.style.outline = '2px solid #3679ee';
        window.webkit.messageHandlers.previewSelection.postMessage({
          url: location.href, title: document.title.slice(0, 120),
          locator: locator(el), tag: el.tagName.toLowerCase(), text
        });
      }
      document.addEventListener('click', e => {
        if (!enabled || !e.isTrusted) return;
        e.preventDefault(); e.stopImmediatePropagation(); select(e.target);
      }, true);
      document.addEventListener('selectionchange', e => {
        if (!e.isTrusted) return;
        const s = getSelection();
        if (s && !s.isCollapsed && s.anchorNode) select(s.anchorNode.parentElement, s.toString());
      });
      new MutationObserver(() => {
        if (picked) { clear(); window.webkit.messageHandlers.previewSelection.postMessage({clear: 'true'}); }
      }).observe(document.documentElement, {subtree: true, childList: true, characterData: true});
    })();
    """#
}
