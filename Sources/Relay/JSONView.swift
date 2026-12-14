import Foundation

// Fork: a page that is JSON can be read. WebKit shows one as the text that
// was sent, often a single line a megabyte long. Here it is laid out as a
// tree that folds, in colour, with a switch at the top right between that
// and the text as it came (Formatted, Raw). Firefox does the same.
//
// In Relay's world, the main frame only, and only for a document WebKit
// made from JSON itself: its type is JSON (application/json, anything
// +json) or it is plain text named .json, its body is the one <pre> WebKit
// writes, and the text parses. Anything else is left exactly as it was.
//
// The text is the truth: a number is shown as it was written (JSON.parse
// would round 12345678901234567890), a key twice is shown twice, and Raw is
// WebKit's own <pre>, never rebuilt. The tree is made as it is opened, 500
// rows of a list at a time, so a long file opens as fast as a short one.
// Styles go in a constructed sheet, which a page's Content-Security-Policy
// has no say over.
enum JSONView {
    /// Settings › General › Pages › Show JSON formatted. Off, a JSON page
    /// opens as its text, with the switch still there.
    @MainActor static var formatted = true

    /// The script for a tab's next page, as the setting stands.
    @MainActor static var script: String { formatted ? opensFormatted : opensRaw }

    static let opensFormatted = body.replacingOccurrences(of: "RELAY_JSON_RAW", with: "false")
    static let opensRaw = body.replacingOccurrences(of: "RELAY_JSON_RAW", with: "true")

    /// View › Switch JSON View: the other of the two, on a JSON page.
    /// Answers whether there was one to switch.
    static let flip = "(function () { var v = window.__relayJSON; if (!v) return false; v.show(!v.raw); return true; })()"

    /// What the page is showing: "raw", "formatted", or nil when it isn't JSON.
    static let state = "(function () { var v = window.__relayJSON; return v ? (v.raw ? 'raw' : 'formatted') : null; })()"

    private static let body = #"""
    (function (startRaw) {
      if (window.top !== window || window.__relayJSON) return;
      var type = (document.contentType || '').toLowerCase();
      var json = type === 'application/json' || type === 'text/json' || /\+json$/.test(type);
      var named = /\.(json|geojson|jsonld|webmanifest|map)$/i.test(location.pathname);
      if (!json && !(type === 'text/plain' && named)) return;
      var page = document.body;
      var pre = page && page.children.length === 1 ? page.firstElementChild : null;
      if (!pre || pre.tagName !== 'PRE') return;
      var text = pre.textContent;
      if (!text || text.length > 10000000) return;
      var first = text.replace(/^[\s\uFEFF]+/, '').charAt(0);
      if (first !== '{' && first !== '[') return;
      try { JSON.parse(text); } catch (e) { return; }

      // The text is known to be JSON, so reading it again only has to find
      // where each value starts and ends.
      var at = 0, size = text.length;
      function space() {
        for (; at < size; at++) {
          var c = text.charCodeAt(at);
          if (c !== 32 && c !== 10 && c !== 13 && c !== 9 && c !== 0xFEFF) return;
        }
      }
      function string() {
        var from = at++;
        for (;;) {
          var c = text.charCodeAt(at);
          if (c === 34) break;
          at += c === 92 ? 2 : 1;
        }
        return text.slice(from, ++at);
      }
      function value() {
        space();
        var c = text.charAt(at);
        if (c === '{' || c === '[') {
          var list = c === '[', items = [];
          at++;
          space();
          if (text.charAt(at) === (list ? ']' : '}')) { at++; return { kind: list ? 'a' : 'o', items: items }; }
          for (;;) {
            var key = null;
            if (!list) { space(); key = string(); space(); at++; }
            items.push([key, value()]);
            space();
            var end = text.charAt(at++);
            if (end !== ',') break;
          }
          return { kind: list ? 'a' : 'o', items: items };
        }
        if (c === '"') return { kind: 's', raw: string() };
        var from = at;
        for (; at < size; at++) {
          var d = text.charCodeAt(at);
          if (d === 44 || d === 93 || d === 125 || d === 32 || d === 10 || d === 13 || d === 9) break;
        }
        return { kind: c === 't' || c === 'f' ? 'b' : c === 'n' ? 'z' : 'n', raw: text.slice(from, at) };
      }
      var root;
      try { root = value(); } catch (e) { return; }

      var sheet = new CSSStyleSheet();
      sheet.replaceSync([
        ':root { color-scheme: light dark; }',
        '#relay-json { font: 12px/1.55 ui-monospace, SFMono-Regular, Menlo, monospace; padding: 4px 8px 24px 18px;',
        '  white-space: pre-wrap; overflow-wrap: anywhere; color: CanvasText;',
        '  --key: #8a2aa3; --str: #0a6b2d; --num: #1a4fd6; --lit: #b0500f; --dim: #7a7a7a; }',
        '@media (prefers-color-scheme: dark) { #relay-json { --key: #d9a8ff; --str: #8fd49a; --num: #8ab4ff; --lit: #ffb074; --dim: #9a9a9a; } }',
        '#relay-json .kids { padding-left: 1.6em; border-left: 1px solid color-mix(in srgb, CanvasText 12%, transparent); margin-left: 0.3em; }',
        '#relay-json .shut > .kids, #relay-json .shut > .tail { display: none; }',
        '#relay-json .n:not(.shut) > .h > .sum { display: none; }',
        '#relay-json .h { position: relative; }',
        '#relay-json .t { position: absolute; left: -1.2em; width: 1.2em; text-align: center; cursor: default; color: var(--dim); user-select: none; -webkit-user-select: none; }',
        '#relay-json .t::before { content: "▾"; }',
        '#relay-json .shut > .h > .t::before { content: "▸"; }',
        '#relay-json .t:hover { color: CanvasText; }',
        '#relay-json .k { color: var(--key); }',
        '#relay-json .s, #relay-json .s a { color: var(--str); }',
        '#relay-json .nu { color: var(--num); }',
        '#relay-json .l { color: var(--lit); }',
        '#relay-json .sum { color: var(--dim); cursor: default; }',
        '#relay-json .more { color: var(--dim); cursor: default; text-decoration: underline; }',
        '#relay-json-bar { position: fixed; top: 8px; right: 14px; z-index: 2147483647; display: flex; gap: 6px;',
        '  font: 11px/1 -apple-system, system-ui, sans-serif; user-select: none; -webkit-user-select: none; }',
        '#relay-json-bar .set { display: flex; border-radius: 7px; overflow: hidden; background: color-mix(in srgb, Canvas 86%, CanvasText);',
        '  box-shadow: 0 0 0 1px color-mix(in srgb, CanvasText 16%, transparent), 0 1px 4px rgba(0,0,0,.18); }',
        '#relay-json-bar button { all: unset; padding: 6px 10px; color: CanvasText; cursor: default; }',
        '#relay-json-bar button:hover { background: color-mix(in srgb, CanvasText 10%, transparent); }',
        '#relay-json-bar button.on { background: color-mix(in srgb, CanvasText 20%, transparent); font-weight: 600; }',
        '#relay-json-bar .fold[hidden] { display: none; }'
      ].join('\n'));
      document.adoptedStyleSheets = document.adoptedStyleSheets.concat([sheet]);

      function el(tag, name, words) {
        var made = document.createElement(tag);
        if (name) made.className = name;
        if (words != null) made.textContent = words;
        return made;
      }
      var kept = new WeakMap();   // a folding row's node, and how many of its rows are made
      var STEP = 500;

      function make(key, node, last) {
        var box = el('div', 'n'), head = el('div', 'h');
        box.appendChild(head);
        if (key !== null) {
          head.appendChild(el('span', 'k', key));
          head.appendChild(document.createTextNode(': '));
        }
        var comma = last ? '' : ',';
        if (node.kind === 'o' || node.kind === 'a') {
          var open = node.kind === 'o' ? '{' : '[', close = node.kind === 'o' ? '}' : ']';
          var count = node.items.length;
          if (!count) { head.appendChild(document.createTextNode(open + close + comma)); return box; }
          head.insertBefore(el('span', 't'), head.firstChild);
          head.appendChild(document.createTextNode(open));
          head.appendChild(el('span', 'sum', ' ' + count + (count === 1 ? ' item ' : ' items ') + close + comma));
          box.appendChild(el('div', 'kids'));
          box.appendChild(el('div', 'h tail', close + comma));
          box.classList.add('fold', 'shut');
          kept.set(box, { node: node, made: 0 });
          return box;
        }
        var words = el('span', node.kind === 's' ? 's' : node.kind === 'n' ? 'nu' : 'l');
        var link = null;
        if (node.kind === 's' && node.raw.length < 2100 && /^"https?:\/\/[^\s"\\]+"$/.test(node.raw)) link = node.raw.slice(1, -1);
        if (link) {
          var a = el('a', null, link);
          a.href = link;
          a.rel = 'noreferrer';
          words.appendChild(document.createTextNode('"'));
          words.appendChild(a);
          words.appendChild(document.createTextNode('"'));
        } else {
          words.textContent = node.raw;
        }
        head.appendChild(words);
        if (comma) head.appendChild(document.createTextNode(comma));
        return box;
      }

      // The next rows of an open list, and the row that asks for the rest.
      function fill(box) {
        var state = kept.get(box), kids = box.children[1], items = state.node.items;
        var asked = kids.lastElementChild;
        if (asked && asked.classList.contains('more')) kids.removeChild(asked);
        var until = Math.min(items.length, state.made + STEP), part = document.createDocumentFragment();
        for (var i = state.made; i < until; i++) part.appendChild(make(items[i][0], items[i][1], i === items.length - 1));
        var added = until - state.made;
        state.made = until;
        if (until < items.length) part.appendChild(el('div', 'more', 'Show more (' + (items.length - until) + ' left)'));
        kids.appendChild(part);
        return added;
      }
      function open(box) {
        box.classList.remove('shut');
        return kept.get(box).made ? 0 : fill(box);
      }
      // Level by level, until ROWS more have been made: the top of a long
      // file is all open and its depths are not.
      function spread(from, rows) {
        var queue = [from];
        while (queue.length && rows > 0) {
          var box = queue.shift();
          rows -= open(box);
          var kids = box.children[1].children;
          for (var i = 0; i < kids.length; i++) if (kept.has(kids[i])) queue.push(kids[i]);
        }
      }

      var view = el('div');
      view.id = 'relay-json';
      var top = make(null, root, true);
      view.appendChild(top);
      view.addEventListener('click', function (event) {
        var hit = event.target;
        if (!(hit instanceof Element)) return;
        if (hit.classList.contains('more')) { fill(hit.parentNode.parentNode); return; }
        if (!hit.classList.contains('t') && !hit.classList.contains('sum')) return;
        var box = hit.parentNode.parentNode;
        if (!kept.has(box)) return;
        if (!box.classList.contains('shut')) box.classList.add('shut');
        else if (event.altKey) spread(box, 5000);
        else open(box);
      });

      var bar = el('div');
      bar.id = 'relay-json-bar';
      var fold = el('div', 'set fold'), sides = el('div', 'set');
      var all = el('button', null, 'Expand All'), none = el('button', null, 'Collapse All');
      var pretty = el('button', null, 'Formatted'), plain = el('button', null, 'Raw');
      fold.appendChild(all); fold.appendChild(none);
      sides.appendChild(pretty); sides.appendChild(plain);
      bar.appendChild(fold); bar.appendChild(sides);

      var built = false;
      var api = { raw: true, show: show };
      function show(raw) {
        if (!raw && !built) {
          built = true;
          if (kept.has(top)) spread(top, 3000);
          page.appendChild(view);
        }
        api.raw = raw;
        pre.hidden = !raw;
        view.hidden = raw;
        fold.hidden = raw;
        pretty.classList.toggle('on', !raw);
        plain.classList.toggle('on', raw);
      }
      pretty.addEventListener('click', function () { show(false); });
      plain.addEventListener('click', function () { show(true); });
      all.addEventListener('click', function () { if (kept.has(top)) spread(top, 50000); });
      none.addEventListener('click', function () {
        var wide = view.querySelectorAll('.fold:not(.shut)');
        for (var i = 0; i < wide.length; i++) if (wide[i] !== top) wide[i].classList.add('shut');
      });
      page.appendChild(bar);
      window.__relayJSON = api;
      show(startRaw);
    })(RELAY_JSON_RAW);
    """#
}
