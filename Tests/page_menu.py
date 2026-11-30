#!/usr/bin/env python3
"""Fork: a page with a right-click menu of its own keeps the right button,
and ⌘ with the right button is Relay's menu (PageMenu.swift).

    RELAY_BENCH=1 RELAY_DEST=~/Library/Caches/relay-bench-build ./install.sh
    RELAY_PROBE_APP="$(./probe.sh ~/Library/Caches/relay-bench-build/Relay.app)" python3 Tests/page_menu.py

The page stands in for n8n's canvas: it cancels the browser's menu on a first
right-click of a spot and lets it through on the next, as n8n does to shut
its own menu. The right button is pressed through the page's own view (the
bench's linkmenu); no window is shown.
"""
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import split_view as sv  # noqa: E402

sv.use("page-menu")

# #app keeps the button every other time; #plain never does. What the page
# heard, and whether the browser's menu was cancelled once every listener had
# run, are kept for the test to read.
PAGE = """(function () {
  document.body.style.margin = '0';
  document.body.innerHTML = '<div id="app" style="height:200px;background:#246">'
    + '<input id="field" style="position:absolute;left:20px;top:140px;width:200px;height:30px"></div>'
    + '<div id="plain" style="height:300px;background:#eee"></div>';
  window.__heard = 0; window.__cancelled = [];
  var open = false;
  document.getElementById('app').addEventListener('contextmenu', function (e) {
    window.__heard += 1;
    e.stopPropagation();
    if (open) { open = false; return; }
    e.preventDefault(); open = true;
  });
  window.addEventListener('contextmenu', function (e) {
    setTimeout(function () { window.__cancelled.push(e.defaultPrevented); }, 0);
  }, true);
  return true;
})()"""


def press(tab, x, y, command=False):
    r = sv.cmd({"do": "linkmenu", "id": tab, "x": x, "y": y, "pick": "no such item", "command": command})
    time.sleep(0.3)
    return r["menu"], sv.ev(tab, "window.__heard"), sv.ev(tab, "window.__cancelled")


def main():
    t = sv.T()
    try:
        sv.setup(); sv.launch()
        a = sv.page("a"); sv.sp("select", id=a); time.sleep(0.4)
        sv.ev(a, PAGE); time.sleep(0.3)
        menu, heard, cancelled = press(a, 300, 60)
        t.ok("the page's menu, first right-click: the page hears it and no menu of Relay's comes",
             menu == [] and heard == 1 and cancelled == [True], (menu, heard, cancelled))
        menu, heard, cancelled = press(a, 300, 60)
        t.ok("the same spot again, where the page lets the browser's through: still none of Relay's",
             menu == [] and heard == 2 and cancelled == [True, True], (menu, heard, cancelled))
        menu, heard, cancelled = press(a, 300, 60, command=True)
        t.ok("with ⌘: Relay's menu, and the page hears nothing of it",
             "Reload" in menu and heard == 2 and cancelled == [True, True], (menu, heard, cancelled))
        menu, heard, cancelled = press(a, 300, 320)
        t.ok("a part of the page with no menu of its own: Relay's, as before",
             "Reload" in menu and cancelled[-1] is False, (menu, cancelled))
        # A text field inside the app's part: the page's choice each time,
        # and Relay's menu (Paste) whenever the page lets it through.
        before = len(cancelled)
        press(a, 60, 155); _, _, cancelled = press(a, 60, 155)
        t.ok("a text field there: cancelled only when the page cancels it",
             sorted(cancelled[before:]) == [False, True], cancelled[before:])
    finally:
        t.done(); sv.finish()
    sys.exit(1 if t.failed else 0)


if __name__ == "__main__":
    main()
