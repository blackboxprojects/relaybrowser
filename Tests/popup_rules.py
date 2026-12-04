#!/usr/bin/env python3
"""Fork: a window a page opens to somewhere the lists name as a pop-up is
refused, or shut once it is sent there (PopupRules.swift).

    RELAY_BENCH=1 RELAY_DEST=~/Library/Caches/relay-bench-build ./install.sh
    RELAY_PROBE_APP="$(./probe.sh ~/Library/Caches/relay-bench-build/Relay.app)" python3 Tests/popup_rules.py

The page stands in for a site with an advertising script: on a click it
opens a window straight to the advertiser, or a blank one it then sends
there, the way that gets past a filter asked only of window.open's address.
The advertiser is the test server under its other name (localhost for
127.0.0.1), so no request leaves the machine.
"""
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import split_view as sv  # noqa: E402

sv.use("popup-rules")
AD = f"http://localhost:{sv.srv.server_port}"

PAGE = """(function () {
  document.body.innerHTML = ['direct', 'blank', 'fine'].map(function (id) {
    return '<button id="' + id + '" style="display:block;width:200px;height:40px;margin:10px">' + id + '</button>';
  }).join('');
  document.getElementById('direct').onclick = function () { window.open('%s/ad'); };
  document.getElementById('blank').onclick = function () {
    var w = window.open('about:blank');
    setTimeout(function () { w.location = '%s/ad'; }, 300);
  };
  document.getElementById('fine').onclick = function () { window.open('/fine'); };
  return true;
})()""" % (AD, AD)


def tabs():
    return [x["url"] for x in sv.cmd({"do": "tabs"})["tabs"]]


def click(tab, id):
    sv.cmd({"do": "select", "id": tab}); time.sleep(0.3)
    sv.cmd({"do": "tap", "id": tab, "selector": "#" + id}); time.sleep(1.5)
    return tabs()


def blocked(tab):
    return sv.cmd({"do": "popups", "id": tab}).get("blocked", [])


def main():
    t = sv.T()
    try:
        sv.setup(); sv.launch()
        a = sv.page("a"); sv.sp("select", id=a); time.sleep(0.4)
        sv.ev(a, PAGE); time.sleep(0.3)
        before = tabs()
        now = click(a, "direct")
        t.ok("with no list, the window opens as before", len(now) == len(before) + 1 and any(u.startswith(AD) for u in now), now)

        sv.cmd({"do": "popuprules", "text": "||localhost^$popup\n"})
        before = tabs()
        now = click(a, "direct")
        t.ok("opened straight to the advertiser: refused, no tab made", now == before, now)
        t.ok("and the tab that asked says so", any(u.startswith(AD) for u in blocked(a)), blocked(a))
        now = click(a, "blank")
        t.ok("opened blank and then sent there: shut", now == before, now)
        now = click(a, "fine")
        t.ok("a window to the site's own page still opens", len(now) == len(before) + 1 and now[-1].endswith("/fine") or any(u.endswith("/fine") for u in now), now)

        sv.cmd({"do": "popuprules"})
        before = tabs()
        now = click(a, "direct")
        t.ok("the list taken off: it opens again", len(now) == len(before) + 1, now)
    finally:
        t.done(); sv.finish()
    sys.exit(1 if t.failed else 0)


if __name__ == "__main__":
    main()
