#!/usr/bin/env python3
"""see_guest_stub - A FIXTURE, NOT THE OS. It stands where the guest stands so the host side can be
tested without a boot: it dials the broker's guest port and answers requests in the shapes the real
service was recorded answering in (the strings below are copied from the see lane's own transcripts,
not invented).

WHAT IT PROVES: the broker, the client and the MCP server frame, queue, time out and fail correctly.
WHAT IT DOES NOT PROVE: anything about the guest. A stub that answers is exactly the thing this row
must not mistake for a boot - so it says so on stderr, and every rig that uses it labels its output
FIXTURE.

usage: see_guest_stub.py --port 7717 [--die-after N] [--refuse-act]
"""
import argparse, socket, sys, time

BANNER = """SEE 1 rev=2 widgets=7
kinds w=window c=control r=region t=text l=link i=opaque, read from the drawn shape; l = a rect the app declared with no fill
marks ^ external(page/program) ! no-text ~ offscreen # app-truncated more continues-below
see | see <id> [n] | see since=<rev> [all] | act <id> click|type|key <arg> [from=<id>] [v=<gen>] | journal [n]
act -> ack, then D rev since, counts, what changed. Nothing states availability: the diff is that answer"""

DESK = """S gen=1 rev=2 win=0 nodes=7 focus=none
c dock:launcher
c dock:notes
c dock:settings
c dock:terminal
c dock:files
c dock:browser 677,587 42x42
c dock:appstore
... 12 more"""

BROWSER = """D rev=3 gen=2 win=1 nodes=9 focus=browser
+w browser 832x488
+r b:page rect=97,180 830x363 8t 1i ^
+l b:l0 "About this machine" +offscreen
+c win:min 928,64 20x20
+c b:address 160,84 620x28 "about:blank"
... 4 more"""

PAGE = """N r b:page rect=97,180 830x363 8t 1i ^
t b:t0 "This page is a file on this machine, drawn by the OS's own browser."
t b:t1 "It has text, a link, and more below the fold than fits in the pane."
t b:t2 "The page says it continues: the region carries 8 text runs and 1 image."
i b:i0 !notext
more 6 runs below the fold; see b:page 40"""

SCROLLED = """D rev=4 gen=3 win=1 nodes=5 focus=browser
~r b:page rect=97,180 830x363 8t 1i ^
+t b:t3 "Second screen of the same page, after one page-down."
+l b:l1 "Next" 
... 3 more"""


class Stub:
    def __init__(self, port, die_after, refuse_act, chrome_first=False, greet=False, slow_act=0.0):
        self.s = socket.create_connection(("127.0.0.1", port), timeout=10)
        self.rev, self.gen = 2, 1
        self.browser = False
        self.scrolled = False
        self.n = 0
        self.die_after = die_after
        self.refuse_act = refuse_act
        self.chrome_first = chrome_first
        self.greet = greet
        # A SLOW ACT, WHICH IS WHAT THE GUEST DOES WHEN THE DISPATCH OPENS AN APP (2026-12-26, act row):
        # the answer is written after the dispatch returns, so a client with a short window sees
        # nothing and the answer arrives late. Fixture only.
        self.slow_act = slow_act

    def answer(self, line):
        self.n += 1
        if self.die_after and self.n > self.die_after:
            return None
        if line == "hello":
            return BANNER
        if line == "status":
            return "ok status guest=up"
        if line.startswith("act "):
            if self.slow_act:
                time.sleep(self.slow_act)
            if self.refuse_act:
                return "err stale screen: v=1 is not the current gen=3; re-read before acting"
            parts = line.split()
            wid = parts[1] if len(parts) > 1 else "?"
            if wid == "dock:browser" and not self.browser:
                self.browser = True
                self.rev += 1
                self.gen += 1
                return "ok click dock:browser at=677,587 rect=42x42 ack=sent\n" + BROWSER
            if wid == "b:bar" and self.browser:
                return "ok key pagedown ack=sent"      # a location bar has nothing to scroll
            if wid == "b:page" and self.browser:
                self.rev += 1
                self.gen += 1
                return "ok key pagedown ack=sent\n" + SCROLLED
            return "ok click %s ack=sent" % wid
        if line.startswith("see since="):
            self.rev += 1
            return "D rev=%d gen=%d win=1 nodes=2 focus=browser\n=b:page\n" % (self.rev, self.gen)
        if line.startswith("see ") and len(line.split()) > 1 and line.split()[1] not in ("since",):
            wid = line.split()[1]
            if wid == "b:bar":
                # THE SHAPE FROM THE 25 DEC BOOT: the browser's chrome region, which returns its
                # children and no text of its own. A probe that drills this and calls it a protocol
                # failure is a probe that cannot tell chrome from content.
                return ('N r b:bar rect=97,56 830x24 1t\n'
                        'c b:tab "Blank Browser"\n'
                        'c b:tabclose 20,60 12x12\n'
                        't b:title "BBC - Home"\n'
                        'c b:address 160,84 620x28 "https://www.bbc.co.uk/"')
            if wid == "b:page":
                return PAGE
            if wid == "browser":
                return BROWSER
            return "err no node %s in the last frame" % wid
        if line == "see":
            if not self.browser:
                return DESK
            if self.chrome_first:
                return ("S gen=%d rev=%d win=1 nodes=28 focus=browser\n"
                        "w browser 832x488\nc win:min\nc win:max\nc win:close\nc b:strip\n"
                        "r b:bar rect=97,56 830x24 1t\n"
                        "r b:page rect=97,180 830x363 8t 1i ^\n... 16 more" % (self.gen, self.rev))
            return ("S gen=%d rev=%d win=1 nodes=9 focus=browser\n"
                    "w browser 832x488\nc win:min\nc b:address \"about:blank\"\n"
                    "r b:page rect=97,180 830x363 8t 1i ^\n... 4 more" % (self.gen, self.rev))
        if line == "journal":
            return "journal 2 entries: see rev=2, act dock:browser click"
        return "err unknown request %r" % line

    def run(self):
        if self.greet:
            # AN IMAGE THAT SPEAKS FIRST: the banner goes out on ESTAB, before any request. This is the
            # shape the fix asks for, and it is here so the host side can be tested against it.
            self.s.sendall(BANNER.encode() + b"\n.\n")
        buf = b""
        while True:
            try:
                chunk = self.s.recv(4096)
            except OSError:
                return
            if not chunk:
                return
            buf += chunk
            while b"\n" in buf:
                raw, _, buf = buf.partition(b"\n")
                line = raw.decode("utf-8", "replace").strip()
                if line == "quit":
                    continue          # a client hanging up does not end the guest's session
                out = self.answer(line)
                if out is None:
                    sys.stderr.write("[stub] FIXTURE: dying on purpose after %d requests\n" % self.n)
                    return
                self.s.sendall(out.encode() + b"\n.\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7717)
    ap.add_argument("--die-after", type=int, default=0)
    ap.add_argument("--refuse-act", action="store_true")
    ap.add_argument("--greet", action="store_true",
                    help="send the banner unprompted on connect, as an image that greets will")
    ap.add_argument("--slow-act", type=float, default=0.0,
                    help="answer an act after this many seconds, the way a dispatch that opens an "
                         "app does")
    ap.add_argument("--chrome-first", action="store_true",
                    help="describe the browser the way the 25 Dec boot did: chrome region first")
    a = ap.parse_args()
    sys.stderr.write("[stub] FIXTURE: a stand-in for the guest. Nothing here proves the guest.\n")
    Stub(a.port, a.die_after, a.refuse_act, a.chrome_first, a.greet, a.slow_act).run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
