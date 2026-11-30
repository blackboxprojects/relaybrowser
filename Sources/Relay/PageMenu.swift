import Foundation

// Fork: a page with a right-click menu of its own keeps the right button.
//
// A web app that draws its own menu (n8n's canvas, a sheet, a board) cancels
// the browser's on the contextmenu event, and WebKit then shows none. Two
// things were still in the way. Some of them let the browser's menu through
// on purpose now and then: n8n does on a second right-click of the same
// spot, so its menu went and Relay's came up over it. And where a page keeps
// the button there was no way to Relay's own menu at all.
//
// So, in every frame:
//
//  - ⌘ held with the right button is always Relay's menu. The page never
//    hears of the click, so it draws nothing and cancels nothing.
//  - Where a page has once cancelled the browser's menu, a later right-click
//    on that part of the page is cancelled for it. The page still hears the
//    click, and opens or shuts its own menu as it likes.
//
// A link, a picture, a video, a text field and selected text are left alone
// by the second rule: Relay's menu has items there that the page's has not
// (Open Link in New Tab, Copy, Paste), and a page that wants the button
// there cancels it itself each time.
enum PageMenu {
    static let watch = """
    (function () {
      if (window.__relayPageMenu) return;
      window.__relayPageMenu = true;
      // The parts of this page where the page showed a menu of its own.
      var kept = new WeakSet();
      // How far up from the element pressed a part reaches: n8n's node is a
      // few elements deep, and a press on its icon and one on its name are
      // the same node to it.
      var reach = 4;

      function elements(e) {
        return e.composedPath().filter(function (el) {
          return el.tagName && el !== document.body && el !== document.documentElement;
        });
      }
      // Where Relay's menu has items of its own.
      function own(path) {
        for (var i = 0; i < path.length; i++) {
          var tag = path[i].tagName.toLowerCase();
          if ((tag === 'a' || tag === 'area') && path[i].hasAttribute('href')) return true;
          if (tag === 'img' || tag === 'video' || tag === 'audio' || tag === 'input' || tag === 'textarea'
              || tag === 'select' || path[i].isContentEditable) return true;
        }
        var picked = window.getSelection && window.getSelection();
        return !!picked && !picked.isCollapsed && String(picked).trim() !== '';
      }

      // On the window, and first: before any listener of the page's.
      window.addEventListener('contextmenu', function (e) {
        // A right-click of yours only: a page can dispatch one itself.
        if (!e.isTrusted) return;
        if (e.metaKey) {
          // The picture's menu is Relay's too, and is asked for from a
          // listener this stops (ImageMenu.swift).
          if (window.__officeImagesMenu) window.__officeImagesMenu(e);
          e.stopImmediatePropagation();
          return;
        }
        var path = elements(e);
        if (own(path)) return;
        if (path.some(function (el) { return kept.has(el); })) { e.preventDefault(); return; }
        // Read once the page's listeners have all run.
        setTimeout(function () {
          if (!e.defaultPrevented) return;
          path.slice(0, reach + 1).forEach(function (el) { kept.add(el); });
        }, 0);
      }, true);
    })();
    """
}
