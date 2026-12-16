import Foundation

/// Runs in a private content world so page scripts cannot see or replace it; DOM events are shared, so the submit listener still blocks.
enum PageScript {
    static let source = #"""
if (!globalThis.__bicyclePageTools) {
(() => {
  // A submit is blocked while an agent action is running and the person has
  // not approved it. The window is time-based because a page may submit a
  // moment after the click that caused it.
  let armedUntil = 0;
  let approvedUntil = 0;
  let blocked = null;
  const ACTION_WINDOW_MS = 1500;

  function onSubmit(event) {
    const now = Date.now();
    if (now < armedUntil && now >= approvedUntil) {
      event.preventDefault();
      event.stopImmediatePropagation();
      const form = event.target;
      blocked = {
        control: event.submitter ? nameOf(event.submitter) : '',
        form: form && form.getAttribute ? (form.getAttribute('aria-label') || form.getAttribute('name') || form.id || '') : '',
        action: form && form.action ? String(form.action) : ''
      };
    }
  }

  function watch(doc) {
    if (!doc || doc.__bicycleWatched) return;
    try {
      doc.addEventListener('submit', onSubmit, true);
      doc.__bicycleWatched = true;
    } catch (e) {}
  }
  watch(document);

  // When the document last changed, for telling a settled page from one
  // still rendering. Child and text changes only: attribute changes include
  // animations that never stop.
  let lastMutation = Date.now();
  try {
    new MutationObserver(() => { lastMutation = Date.now(); })
      .observe(document, { childList: true, subtree: true, characterData: true });
  } catch (e) {}

  function arm(approved) {
    const until = Date.now() + ACTION_WINDOW_MS;
    armedUntil = until;
    approvedUntil = approved ? until : 0;
    blocked = null;
  }

  function clean(text, max) {
    const s = String(text || '').replace(/\s+/g, ' ').trim();
    return s.length > max ? s.slice(0, max - 1) + '…' : s;
  }

  function textOfIds(el, ids) {
    const doc = el.ownerDocument;
    return ids.split(/\s+/).map(id => {
      const target = doc.getElementById(id);
      return target ? (target.innerText || target.textContent || '') : '';
    }).join(' ');
  }

  function nameOf(el) {
    if (!el || !el.getAttribute) return '';
    const label = el.getAttribute('aria-label');
    if (label && label.trim()) return clean(label, 80);
    const labelledBy = el.getAttribute('aria-labelledby');
    if (labelledBy) {
      const text = clean(textOfIds(el, labelledBy), 80);
      if (text) return text;
    }
    const tag = el.tagName.toLowerCase();
    if (tag === 'input' || tag === 'textarea' || tag === 'select') {
      const type = (el.type || '').toLowerCase();
      if (['submit', 'button', 'reset'].includes(type) && el.value) return clean(el.value, 80);
      if (type === 'image' && el.alt) return clean(el.alt, 80);
      if (el.labels && el.labels.length) {
        const text = clean(Array.from(el.labels).map(l => l.innerText || l.textContent).join(' '), 80);
        if (text) return text;
      }
      if (el.placeholder) return clean(el.placeholder, 80);
      if (el.title) return clean(el.title, 80);
      if (el.name) return clean(el.name, 80);
      return '';
    }
    const text = clean(el.innerText || el.textContent, 80);
    if (text) return text;
    const img = el.querySelector && el.querySelector('img[alt], svg[aria-label]');
    if (img) {
      const alt = img.getAttribute('alt') || img.getAttribute('aria-label');
      if (alt && alt.trim()) return clean(alt, 80);
    }
    if (el.title) return clean(el.title, 80);
    const titled = el.querySelector && el.querySelector('[title], [aria-label]');
    if (titled) return clean(titled.getAttribute('aria-label') || titled.getAttribute('title'), 80);
    return '';
  }

  function roleOf(el) {
    const explicit = el.getAttribute('role');
    if (explicit) return explicit.split(/\s+/)[0];
    const tag = el.tagName.toLowerCase();
    if (tag === 'a') return 'link';
    if (tag === 'button' || tag === 'summary') return 'button';
    if (tag === 'select') return el.multiple ? 'listbox' : 'combobox';
    if (tag === 'textarea') return 'textbox';
    if (/^h[1-6]$/.test(tag)) return 'heading';
    if (tag === 'input') {
      const type = (el.type || 'text').toLowerCase();
      if (['button', 'submit', 'reset', 'image'].includes(type)) return 'button';
      if (type === 'checkbox') return 'checkbox';
      if (type === 'radio') return 'radio';
      if (type === 'range') return 'slider';
      if (type === 'search') return 'searchbox';
      if (type === 'file') return 'file';
      return 'textbox';
    }
    if (el.isContentEditable) return 'textbox';
    return 'clickable';
  }

  function submitsForm(el) {
    const tag = el.tagName.toLowerCase();
    if (tag === 'button') {
      const type = (el.getAttribute('type') || 'submit').toLowerCase();
      return type === 'submit' && !!el.form;
    }
    if (tag === 'input') {
      const type = (el.type || '').toLowerCase();
      return (type === 'submit' || type === 'image') && !!el.form;
    }
    return false;
  }

  function visible(el) {
    if (!el.getClientRects || el.getClientRects().length === 0) return false;
    if (el.checkVisibility && !el.checkVisibility({ visibilityProperty: true, opacityProperty: false })) return false;
    const rect = el.getBoundingClientRect();
    return rect.width > 0 && rect.height > 0;
  }

  const INTERACTIVE = [
    'a[href]', 'button', 'input:not([type=hidden])', 'select', 'textarea', 'summary',
    '[role=button]', '[role=link]', '[role=tab]', '[role=menuitem]', '[role=checkbox]',
    '[role=option]', '[role=radio]', '[role=switch]', '[role=combobox]', '[role=textbox]',
    '[role=searchbox]', '[onclick]', '[contenteditable=""]', '[contenteditable=true]'
  ].join(',');

  // Every element in document order, through open shadow roots and
  // same-origin frames. Cross-origin frames are listed by address.
  function walk(root, visit, frames) {
    const all = root.querySelectorAll('*');
    for (const el of all) {
      visit(el);
      if (el.shadowRoot) walk(el.shadowRoot, visit, frames);
      const tag = el.tagName;
      if (tag === 'IFRAME' || tag === 'FRAME') {
        let doc = null;
        try { doc = el.contentDocument; } catch (e) { doc = null; }
        if (doc && doc.documentElement) {
          watch(doc);
          walk(doc, visit, frames);
        } else if (el.src) {
          frames.push(el.src);
        }
      }
    }
  }

  const HEADINGS = 'h1,h2,h3,h4,h5,h6';

  // The control a heading is part of, or that is part of it: a link or
  // button inside the heading, or one the heading sits inside. Such a
  // heading is listed through that control rather than on its own line.
  function headingControl(el) {
    const inner = el.querySelector(INTERACTIVE);
    if (inner && visible(inner)) return inner;
    const outer = el.parentElement && el.parentElement.closest(INTERACTIVE);
    return outer || null;
  }

  function wanted(el) {
    const tag = el.tagName.toLowerCase();
    if (/^h[1-6]$/.test(tag)) return !headingControl(el);
    if (el.matches(INTERACTIVE)) return true;
    // A clickable element the page drew itself: the outermost one whose
    // cursor is a pointer, not each of its children that inherit it.
    const style = getComputedStyle(el);
    if (style.cursor !== 'pointer') return false;
    const parent = el.parentElement;
    if (parent && getComputedStyle(parent).cursor === 'pointer') return false;
    if (el.closest && el.parentElement && el.parentElement.closest(INTERACTIVE)) return false;
    return true;
  }

  function shortHref(el) {
    const raw = el.getAttribute('href');
    if (!raw || raw.startsWith('javascript:')) return '';
    let href = el.href || raw;
    try {
      const url = new URL(href, location.href);
      if (url.origin === location.origin) href = url.pathname + url.search + url.hash;
    } catch (e) {}
    return clean(href, 120);
  }

  function describe(el, ref) {
    const role = roleOf(el);
    const tag = el.tagName.toLowerCase();
    const name = nameOf(el);
    let line = `[${ref}] ${role}`;
    if (role === 'heading') {
      const level = /^h([1-6])$/.exec(tag);
      if (level) line += `(${level[1]})`;
    }
    line += ` "${name.replace(/"/g, "'")}"`;
    if (tag === 'a') {
      const href = shortHref(el);
      if (href) line += ` -> ${href}`;
    }
    if (tag === 'input' || tag === 'textarea') {
      const type = (el.type || 'text').toLowerCase();
      if (type === 'checkbox' || type === 'radio') {
        if (el.checked) line += ' checked';
      } else if (type === 'password') {
        if (el.value) line += ' value=(hidden)';
      } else if (!['submit', 'button', 'reset', 'image'].includes(type)) {
        line += ` value="${clean(el.value, 60).replace(/"/g, "'")}"`;
        if (type !== 'text' && type !== 'textarea') line += ` type=${type}`;
      }
    } else if (el.isContentEditable && tag !== 'select') {
      if (role === 'textbox') line += ` value="${clean(el.innerText, 60).replace(/"/g, "'")}"`;
    }
    if (tag === 'select') {
      const chosen = el.selectedOptions && el.selectedOptions[0];
      line += ` value="${chosen ? clean(chosen.text, 40) : ''}"`;
      const options = Array.from(el.options).slice(0, 12).map(o => clean(o.text, 30));
      line += ` options: ${options.join(' | ')}${el.options.length > 12 ? ' | …' : ''}`;
    }
    if (role !== 'heading') {
      // A link or button inside a heading, or around one, carries the
      // heading's level and text, since the heading has no line of its own.
      const heading = (el.closest && el.closest(HEADINGS)) || (el.querySelector && el.querySelector(HEADINGS));
      if (heading) {
        const level = heading.tagName.slice(1);
        const text = clean(heading.innerText || heading.textContent, 80);
        line += text && text !== name ? ` in heading(${level}) "${text.replace(/"/g, "'")}"` : ` heading(${level})`;
      }
    }
    if (el.getAttribute('aria-expanded')) line += ` expanded=${el.getAttribute('aria-expanded')}`;
    if (el.getAttribute('aria-selected') === 'true') line += ' selected';
    if (el.disabled) line += ' disabled';
    if (submitsForm(el)) line += ' submits-form';
    return line;
  }

  function snapshot(maxLines) {
    const limit = maxLines || 400;
    // Refs are rebuilt on every snapshot so an old ref can never name a new
    // element by accident.
    const stale = [];
    const frames = [];
    const lines = [];
    let count = 0;
    let more = 0;
    walk(document, el => {
      if (el.hasAttribute && el.hasAttribute('data-bicycle-ref')) stale.push(el);
    }, []);
    for (const el of stale) el.removeAttribute('data-bicycle-ref');
    walk(document, el => {
      if (!wanted(el) || !visible(el)) return;
      count += 1;
      const ref = 'e' + count;
      el.setAttribute('data-bicycle-ref', ref);
      if (lines.length < limit) lines.push(describe(el, ref));
      else more += 1;
    }, frames);
    const head = [
      `Page: ${clean(document.title, 120)}`,
      `URL: ${location.href}`,
      `Scroll: ${Math.round(scrollY)} of ${Math.max(0, Math.round(document.documentElement.scrollHeight - innerHeight))} px`
    ];
    if (more > 0) lines.push(`… ${more} more elements not listed; scroll or use browser_read_page for text.`);
    for (const src of frames.slice(0, 10)) lines.push(`frame (other site, not readable) ${clean(src, 120)}`);
    return head.concat(lines).join('\n');
  }

  function find(ref) {
    let found = null;
    walk(document, el => {
      if (!found && el.getAttribute && el.getAttribute('data-bicycle-ref') === ref) found = el;
    }, []);
    return found;
  }

  function missing(ref) {
    return { ok: false, error: `No element has ref ${ref}. Refs change after every action; take a new snapshot.` };
  }

  function pointerSequence(el) {
    const rect = el.getBoundingClientRect();
    const x = rect.left + rect.width / 2;
    const y = rect.top + rect.height / 2;
    const base = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, button: 0, view: el.ownerDocument.defaultView };
    try { el.dispatchEvent(new PointerEvent('pointerover', base)); } catch (e) {}
    try { el.dispatchEvent(new MouseEvent('mouseover', base)); } catch (e) {}
    try { el.dispatchEvent(new PointerEvent('pointerdown', base)); } catch (e) {}
    el.dispatchEvent(new MouseEvent('mousedown', base));
    if (el.focus) { try { el.focus({ preventScroll: true }); } catch (e) {} }
    try { el.dispatchEvent(new PointerEvent('pointerup', base)); } catch (e) {}
    el.dispatchEvent(new MouseEvent('mouseup', base));
  }

  function click(ref, approved) {
    const el = find(ref);
    if (!el) return missing(ref);
    if (submitsForm(el) && !approved) {
      return { ok: false, needsApproval: true, control: nameOf(el) || 'submit' };
    }
    el.scrollIntoView({ block: 'center', inline: 'center' });
    // A link that opens a new window would open nothing in a board tab, so
    // it opens in this tab instead.
    const link = el.closest ? el.closest('a[target]') : null;
    if (link && link.getAttribute('target') !== '_self') link.setAttribute('target', '_self');
    arm(!!approved);
    pointerSequence(el);
    el.click();
    return { ok: true, blocked };
  }

  function setValue(el, text) {
    const tag = el.tagName.toLowerCase();
    if (tag === 'input' || tag === 'textarea') {
      const proto = tag === 'input' ? HTMLInputElement.prototype : HTMLTextAreaElement.prototype;
      const setter = Object.getOwnPropertyDescriptor(proto, 'value').set;
      setter.call(el, text);
    } else if (el.isContentEditable) {
      el.focus();
      const selection = el.ownerDocument.getSelection();
      const range = el.ownerDocument.createRange();
      range.selectNodeContents(el);
      selection.removeAllRanges();
      selection.addRange(range);
      if (!el.ownerDocument.execCommand('insertText', false, text)) el.textContent = text;
    } else {
      return false;
    }
    el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: text }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    return true;
  }

  function key(el, name, code) {
    const init = { key: name, code, keyCode: name === 'Enter' ? 13 : 0, which: name === 'Enter' ? 13 : 0, bubbles: true, cancelable: true, composed: true };
    const down = el.dispatchEvent(new KeyboardEvent('keydown', init));
    el.dispatchEvent(new KeyboardEvent('keypress', init));
    el.dispatchEvent(new KeyboardEvent('keyup', init));
    return down;
  }

  // The form a field belongs to: its form owner (which follows the form
  // attribute), else an enclosing form element.
  function formOf(el) {
    if (el.form) return el.form;
    return el.closest ? el.closest('form') : null;
  }

  // Enter in a field counts as a submit only when the field is in a form.
  // Anywhere else it is a key press the page handles itself, such as an
  // app adding a list item, and needs no approval. A submit the page makes
  // on its own is still blocked and asked about.
  function type(ref, text, submit, approved) {
    const el = find(ref);
    if (!el) return missing(ref);
    const form = submit ? formOf(el) : null;
    if (form && !approved) {
      return { ok: false, needsApproval: true, control: nameOf(el) || 'the field' };
    }
    el.scrollIntoView({ block: 'center' });
    if (el.focus) { try { el.focus(); } catch (e) {} }
    arm(!!(form && approved));
    if (!setValue(el, String(text))) return { ok: false, error: `Element ${ref} does not take text.` };
    if (submit) {
      const notHandled = key(el, 'Enter', 'Enter');
      if (notHandled && form && !blocked) {
        try { form.requestSubmit(); } catch (e) { form.submit(); }
      }
    }
    return { ok: true, blocked, inForm: !!form };
  }

  function select(ref, value, approved) {
    const el = find(ref);
    if (!el) return missing(ref);
    if (el.tagName.toLowerCase() !== 'select') return { ok: false, error: `Element ${ref} is not a list box; click it instead.` };
    const wantedValue = String(value);
    const option = Array.from(el.options).find(o => o.value === wantedValue)
      || Array.from(el.options).find(o => clean(o.text, 200).toLowerCase() === wantedValue.toLowerCase())
      || Array.from(el.options).find(o => clean(o.text, 200).toLowerCase().includes(wantedValue.toLowerCase()));
    if (!option) return { ok: false, error: `No option matches "${wantedValue}".` };
    arm(!!approved);
    el.value = option.value;
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    return { ok: true, blocked, chosen: clean(option.text, 60) };
  }

  // The element that scrolls the page: the document when it scrolls, else
  // the largest scrolling container (an app shell that scrolls an inner pane).
  function scroller() {
    const root = document.scrollingElement || document.documentElement;
    if (root.scrollHeight > root.clientHeight + 4) return root;
    let best = null;
    let area = 0;
    for (const el of document.querySelectorAll('*')) {
      if (el.scrollHeight <= el.clientHeight + 4) continue;
      const overflow = getComputedStyle(el).overflowY;
      if (overflow !== 'auto' && overflow !== 'scroll') continue;
      const rect = el.getBoundingClientRect();
      const size = rect.width * rect.height;
      if (size > area) { area = size; best = el; }
    }
    return best || root;
  }

  function scroll(direction, amount) {
    const target = scroller();
    const pages = amount && amount > 0 ? amount : 1;
    const height = (target === document.scrollingElement ? innerHeight : target.clientHeight) * 0.85 * pages;
    const width = innerWidth * 0.85 * pages;
    switch (direction) {
      case 'up': target.scrollBy(0, -height); break;
      case 'left': target.scrollBy(-width, 0); break;
      case 'right': target.scrollBy(width, 0); break;
      case 'top': target.scrollTo(0, 0); break;
      case 'bottom': target.scrollTo(0, target.scrollHeight); break;
      default: target.scrollBy(0, height);
    }
    return { ok: true, position: Math.round(target.scrollTop), height: Math.round(target.scrollHeight) };
  }

  function scrollTo(ref) {
    const el = find(ref);
    if (!el) return missing(ref);
    el.scrollIntoView({ block: 'center' });
    return { ok: true };
  }

  const SKIP = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'SVG', 'CANVAS', 'IFRAME', 'HEAD']);
  const BLOCK = new Set(['P', 'DIV', 'SECTION', 'ARTICLE', 'HEADER', 'FOOTER', 'NAV', 'ASIDE', 'MAIN',
    'UL', 'OL', 'TABLE', 'TBODY', 'THEAD', 'TR', 'FORM', 'FIGURE', 'FIGCAPTION', 'BLOCKQUOTE', 'DL', 'DT', 'DD']);

  function markdown(node, out) {
    for (const child of node.childNodes) {
      if (child.nodeType === Node.TEXT_NODE) {
        const text = child.nodeValue.replace(/\s+/g, ' ');
        if (text.trim()) out.push(text);
        continue;
      }
      if (child.nodeType !== Node.ELEMENT_NODE) continue;
      const tag = child.tagName.toUpperCase();
      if (SKIP.has(tag)) continue;
      if (child.checkVisibility && !child.checkVisibility()) continue;
      const heading = /^H([1-6])$/.exec(tag);
      if (heading) {
        out.push('\n\n' + '#'.repeat(Number(heading[1])) + ' ' + clean(child.innerText, 300) + '\n\n');
        continue;
      }
      if (tag === 'BR') { out.push('\n'); continue; }
      if (tag === 'PRE') { out.push('\n```\n' + child.innerText + '\n```\n'); continue; }
      if (tag === 'LI') { out.push('\n- '); markdown(child, out); continue; }
      if (tag === 'TD' || tag === 'TH') { markdown(child, out); out.push(' | '); continue; }
      if (tag === 'IMG') { const alt = child.getAttribute('alt'); if (alt && alt.trim()) out.push(` [image: ${clean(alt, 80)}] `); continue; }
      const block = BLOCK.has(tag);
      if (block) out.push('\n');
      if (child.shadowRoot) markdown(child.shadowRoot, out);
      markdown(child, out);
      if (block) out.push('\n');
    }
  }

  function readPage(maxChars) {
    const limit = maxChars || 40000;
    const root = document.querySelector('main, [role=main]') || document.body;
    const out = [];
    if (root) markdown(root, out);
    for (const frame of document.querySelectorAll('iframe')) {
      let doc = null;
      try { doc = frame.contentDocument; } catch (e) { doc = null; }
      if (doc && doc.body) { out.push('\n\n--- frame ---\n'); markdown(doc.body, out); }
    }
    let text = out.join('')
      .split('\n').map(line => line.replace(/[ \t]+/g, ' ').trim()).join('\n')
      .replace(/\n{3,}/g, '\n\n').trim();
    let truncated = false;
    if (text.length > limit) { text = text.slice(0, limit); truncated = true; }
    const head = `Page: ${clean(document.title, 120)}\nURL: ${location.href}\n\n`;
    return head + text + (truncated ? `\n\n[truncated at ${limit} characters]` : '');
  }

  function pause(ms) { return new Promise(resolve => setTimeout(resolve, ms)); }

  // A point in the viewport from a ref (the element's centre) or from x
  // and y in CSS pixels.
  function point(ref, x, y) {
    if (ref) {
      const el = find(ref);
      if (!el) return { error: missing(ref).error };
      const rect = el.getBoundingClientRect();
      return { x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 };
    }
    if (typeof x !== 'number' || typeof y !== 'number') return { error: 'Give a ref or both x and y for each end of the drag.' };
    return { x, y };
  }

  // Presses at one point, moves in steps to another and releases, with
  // pointer and mouse events on the element under the pointer at each
  // step. Pages that draw on a canvas or move things by drag listen for
  // these.
  async function drag(fromRef, fromX, fromY, toRef, toX, toY, steps, approved) {
    if (fromRef) {
      const el = find(fromRef);
      if (el) el.scrollIntoView({ block: 'center', inline: 'center' });
    }
    const from = point(fromRef, fromX, fromY);
    if (from.error) return { ok: false, error: from.error };
    const to = point(toRef, toX, toY);
    if (to.error) return { ok: false, error: to.error };
    const count = Math.max(2, Math.min(50, steps || 10));
    const view = window;
    const start = document.elementFromPoint(from.x, from.y);
    if (!start) return { ok: false, error: 'The start of the drag is outside the visible page.' };
    function fire(target, kind, x, y, buttons) {
      const base = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y,
        screenX: x, screenY: y, button: kind.endsWith('move') ? -1 : 0, buttons, view };
      try {
        target.dispatchEvent(new PointerEvent('pointer' + kind,
          Object.assign({ pointerId: 1, pointerType: 'mouse', isPrimary: true, width: 1, height: 1,
            pressure: buttons ? 0.5 : 0 }, base)));
      } catch (e) {}
      try { target.dispatchEvent(new MouseEvent('mouse' + kind, Object.assign({}, base, { button: 0 }))); } catch (e) {}
    }
    arm(!!approved);
    fire(start, 'over', from.x, from.y, 0);
    fire(start, 'down', from.x, from.y, 1);
    if (start.focus) { try { start.focus({ preventScroll: true }); } catch (e) {} }
    await pause(16);
    let x = from.x;
    let y = from.y;
    for (let i = 1; i <= count; i += 1) {
      x = from.x + (to.x - from.x) * i / count;
      y = from.y + (to.y - from.y) * i / count;
      fire(document.elementFromPoint(x, y) || start, 'move', x, y, 1);
      await pause(16);
    }
    fire(document.elementFromPoint(x, y) || start, 'up', x, y, 0);
    return { ok: true, blocked,
      dragged: `from ${Math.round(from.x)},${Math.round(from.y)} to ${Math.round(to.x)},${Math.round(to.y)}` };
  }

  // Words a holding page shows while it checks the browser or loads the
  // real page. Matched only on a page with very few elements.
  const HOLDING = /^(just a moment|one moment|please wait|checking (your|the|if)|verify(ing)? (you|that)|security check|attention required|loading|redirecting|pardon our interruption|are you (a )?(human|robot))/i;

  // Whether the page has finished arriving: loaded, unchanged for a while,
  // and not a blank or holding page.
  function pageState() {
    const body = document.body;
    const elements = body ? body.getElementsByTagName('*').length : 0;
    const text = body ? clean(body.innerText, 300) : '';
    const blank = location.href === 'about:blank' || !body || (elements === 0 && !text);
    const holding = !blank && elements < 150
      && (HOLDING.test(clean(document.title, 120)) || HOLDING.test(text));
    return { href: location.href, ready: document.readyState, quietFor: Date.now() - lastMutation,
      elements, blank, holding };
  }

  function takeBlocked() {
    const value = blocked;
    blocked = null;
    return value;
  }

  globalThis.__bicyclePageTools = { snapshot, readPage, click, type, select, scroll, scrollTo, drag, pageState, takeBlocked };
})();
}
"""#
}
