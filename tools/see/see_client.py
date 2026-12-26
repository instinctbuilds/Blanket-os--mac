#!/usr/bin/env python3
"""Blanket See client - an agent process outside the OS, speaking the see protocol.

WHAT THIS IS. The consumer end of the interface the OS already serves (src/see.c, specified in
SEE.md): one request line in, one answer out, the answer closed by a line that is a single dot.
This file is the client an agent actually uses, and it is deliberately dumb: it composes a line,
reads an answer to its terminator, and returns the text. No vision, no model, no pixels.

TWO WAYS TO ATTACH, and they are the same code:
  --connect HOST:PORT   something is already listening and holds the guest's link (see_broker.py)
  --listen  HOST:PORT   wait for the guest itself to dial (Blanket See is always on: the guest
                        dials out to the host on port 7717 with nothing pressed)

WHAT A SESSION LOOKS LIKE, in protocol terms:
  hello                      -> the banner: protocol version, revision, the kinds and marks
  see                        -> S gen=.. rev=.. win=.. nodes=.. focus=..
                                then node lines, then "... N more" when the snapshot is bounded
  see b:page 40              -> one node, deeper: the page's text runs, not the whole screen
  act b:page key pagedown    -> ok <verb> <id> ... then D rev=.. and what changed
  see since=<rev>            -> the diff against a revision the agent already read

THE ONE THING THIS CLIENT ADDS OVER A SOCKET. It remembers rev and gen, so an agent does not have
to thread revisions through its own prompt, and it sends the gen it last saw on every act so the
service can refuse an action aimed at a screen that has moved (NOCA's stale-action refusal, which
this tree adopted). A refusal is returned as a refusal, never retried silently: an action the agent
did not get is not an action the agent should believe it took.

usage:
  see_client.py --connect 127.0.0.1:7717 describe [--json]
  see_client.py --connect 127.0.0.1:7717 drill b:page [--lines 40]
  see_client.py --connect 127.0.0.1:7717 act b:page key pagedown
  see_client.py --listen 0.0.0.0:7717 --wait 180 describe
  see_client.py --connect 127.0.0.1:7717 session        # describe -> drill -> act -> diff
"""
import argparse, json, math, re, socket, sys, time

TERMINATOR = b"."
DEFAULT_TIMEOUT = 25.0          # the guest answers on a frame tick, not on arrival; be generous
# AN ACT'S ANSWER COMES AFTER THE DISPATCH, AND A DISPATCH CAN BE SLOW (2026-12-26, act row). A click
# that opens an app runs the app's open inside the same call - the browser's open asks for the first
# paint of a page, which can fetch - and the guest writes no byte of the answer until that returns.
# Measured: the same image answered an act in 67 bytes when the client waited, and answered nothing
# when the client gave up. So an act gets a window sized for a dispatch, not for a frame tick, and a
# timeout on an act is reported as "the click may still have landed" rather than as a dead link.
ACT_TIMEOUT = 90.0
KINDS = "wcrtlif"
GEOM = re.compile(r"^-?\d+,-?\d+$")
SIZE = re.compile(r"^\d+x\d+$")


class SeeError(Exception):
    """The service said no, or said nothing usable. Never swallowed, never retried."""


class SeeDown(Exception):
    """The link is gone. The guest's redial is a separate row; do not paper over it."""


def tokens(text):
    """An ESTIMATE only. The tree's own instrument is tools/count_tokens.py; this number is here so
    a caller can see the order of magnitude without that tool, and is labelled an estimate
    everywhere it is printed."""
    return int(math.ceil(len(text) / 3.3))


class Link:
    """One connection to whatever is serving the see protocol."""

    def __init__(self, sock, peer="", timeout=DEFAULT_TIMEOUT):
        self.s = sock
        self.peer = peer
        self.timeout = timeout
        self.sent_chars = 0
        self.recv_chars = 0
        # THE LINK OWES AN ANSWER (2026-12-26, act row). A request that timed out was still SENT, and
        # the guest answers it whenever it finishes - so the next request would read that late answer
        # and take it for its own. One late act and every later reading is off by one answer, silently.
        # After a timeout this holds the request line that is still owed, and every request refuses
        # until resync() has drained it.
        self.owed = None

    @classmethod
    def connect(cls, host, port, timeout=DEFAULT_TIMEOUT):
        s = socket.create_connection((host, port), timeout=timeout)
        return cls(s, "%s:%d" % (host, port), timeout)

    @classmethod
    def listen(cls, host, port, wait=180.0, timeout=DEFAULT_TIMEOUT):
        """Accept the guest's dial. Returns (Link, peer)."""
        ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        ls.bind((host, port))
        ls.listen(1)
        ls.settimeout(1.0)
        end = time.time() + wait
        while time.time() < end:
            try:
                s, peer = ls.accept()
            except socket.timeout:
                continue
            finally:
                pass
            s.settimeout(timeout)
            try:
                ls.close()
            except OSError:
                pass
            return cls(s, "%s:%d" % peer, timeout)
        ls.close()
        raise SeeDown("no dial within %gs on %s:%d - nothing on the host was listening when the "
                      "guest tried, or the guest's link never came up" % (wait, host, port))

    def request(self, line, timeout=None):
        line = line.strip("\n")
        if "\n" in line:
            raise ValueError("a request is one line")
        if self.owed is not None:
            raise SeeError("this link still owes the answer to %r, which timed out; a late answer "
                           "would be read as the answer to %r. Call resync() to drain it, then ask "
                           "again" % (self.owed, line))
        try:
            self.s.sendall(line.encode() + b"\n")
        except OSError as e:
            raise SeeDown("send failed: %s" % e)
        self.sent_chars += len(line) + 1
        buf = b""
        self.s.settimeout(timeout or self.timeout)
        while True:
            try:
                chunk = self.s.recv(65536)
            except socket.timeout:
                self.owed = line
                raise SeeError("no answer to %r within %gs (partial: %d bytes). A bounded snapshot "
                               "answers on the next frame; an ACT's answer comes after its dispatch, "
                               "and a dispatch that opens an app can run a page fetch inside the call. "
                               "This link now owes that answer: call resync() before the next request, "
                               "and for an act ask `journal` and `see` before doing anything else - a "
                               "retried click is a second click."
                               % (line, timeout or self.timeout, len(buf)))
            except OSError as e:
                raise SeeDown("recv failed: %s" % e)
            if not chunk:
                raise SeeDown("the link closed after %d bytes answering %r" % (len(buf), line))
            buf += chunk
            text = buf.decode("utf-8", "replace")
            lines = text.split("\n")
            # the answer ends at a line that is one dot; everything before it is the answer
            for i, ln in enumerate(lines[:-1]):
                if ln.strip() == ".":
                    out = "\n".join(lines[:i])
                    self.recv_chars += len(out)
                    return out
            if len(buf) > 4 << 20:
                raise SeeError("answer to %r passed 4 MiB without a terminator" % line)

    def resync(self, timeout=ACT_TIMEOUT):
        """Drain the answer this link still owes after a timeout, and return it (or "" when nothing
        arrives). The guest answers every request it accepted, so the owed answer does arrive; reading
        to its dot is what puts the stream back in step. Returns None when nothing is owed."""
        if self.owed is None:
            return None
        owed, self.owed = self.owed, None
        buf = b""
        self.s.settimeout(timeout)
        try:
            while True:
                chunk = self.s.recv(65536)
                if not chunk:
                    raise SeeDown("the link closed while draining the late answer to %r" % owed)
                buf += chunk
                lines = buf.decode("utf-8", "replace").split("\n")
                for i, ln in enumerate(lines[:-1]):
                    if ln.strip() == ".":
                        return "\n".join(lines[:i])
        except socket.timeout:
            # Nothing came, so nothing is owed as far as this side can tell: the guest may have dropped
            # the line or the connection. Say so rather than block for ever.
            return ""
        except OSError as e:
            raise SeeDown("recv failed while draining the late answer to %r: %s" % (owed, e))

    def read_greeting(self, timeout=3.0):
        """Read a banner the guest sends before any request, if it sends one. An image that greets on
        ESTAB is telling the host the link is up; an image that does not is silent and this returns
        None. Neither answer is an error."""
        self.s.settimeout(timeout)
        buf = b""
        try:
            while True:
                chunk = self.s.recv(65536)
                if not chunk:
                    return None
                buf += chunk
                lines = buf.decode("utf-8", "replace").split("\n")
                for i, ln in enumerate(lines[:-1]):
                    if ln.strip() == ".":
                        return "\n".join(lines[:i])
        except (socket.timeout, OSError):
            return None

    def close(self):
        """Close the socket. `quit` is deliberately NOT sent: through the broker the guest link is
        shared, and a client hanging up must not end the OS's session. `quit` belongs to a direct
        link to the guest, and the client has no way to know which it holds."""
        try:
            self.s.close()
        except OSError:
            pass


def parse(text):
    """Turn an answer into (header, nodes, notes). Tolerant on purpose: the protocol is line text
    written by a program for programs, and a client that dies on an unexpected token is a client
    an agent cannot trust."""
    header, nodes, notes = {}, [], []
    for raw in text.split("\n"):
        line = raw.rstrip()
        if not line:
            continue
        if line.startswith("SEE "):
            header["banner"] = line
            m = re.search(r"rev=(\d+)", line)
            if m:
                header["rev"] = int(m.group(1))
            continue
        if line.startswith("S "):
            header["kind"] = "snapshot"
            for k in ("gen", "rev", "win", "nodes"):
                m = re.search(r"\b%s=(\d+)" % k, line)
                if m:
                    header[k] = int(m.group(1))
            m = re.search(r"focus=(\S+)", line)
            if m:
                header["focus"] = m.group(1)
            header["raw"] = line
            continue
        if line.startswith("D "):
            header["kind"] = "delta"
            for k in ("gen", "rev", "win", "nodes"):
                m = re.search(r"\b%s=(\d+)" % k, line)
                if m:
                    header[k] = int(m.group(1))
            header["raw"] = line
            continue
        if line.startswith("... "):
            m = re.search(r"\.\.\. (\d+) more", line)
            header["more"] = int(m.group(1)) if m else 0
            continue
        if line.startswith("ok ") or line.startswith("err "):
            notes.append(line)
            continue
        node = parse_node(line)
        if node:
            nodes.append(node)
        else:
            notes.append(line)
    return header, nodes, notes


def parse_node(line):
    """A node line. Two shapes are legal: `c dock:launcher`, and `N c see:switch 906,512 106x28
    "see: on"`; a delta prefixes either with one of + ~ - ."""
    work, mark = line, ""
    # a delta glues its mark to the kind letter: "+w browser 832x488", "~r b:page", "-c win:min".
    # Both that and a separated mark are accepted, because a client that dies on the exact spacing
    # of a mark is a client an agent cannot rely on.
    if work[:1] in "+~-" and work[1:2] == " ":
        mark, work = work[0], work[2:]
    elif work[:1] in "+~-" and len(work) > 1 and work[1] in KINDS:
        mark, work = work[0], work[1:]
    if work.startswith("N "):
        work = work[2:]
    if len(work) < 3 or work[0] not in KINDS or work[1] != " ":
        return None
    kind, rest = work[0], work[2:]
    parts = rest.split(" ")
    wid = parts[0]
    if not wid:
        return None
    tail = parts[1:]
    node = {"kind": kind, "id": wid, "text": "", "rect": None, "counts": {}, "marks": []}
    if mark:
        node["mark"] = mark
    i = 0
    while i < len(tail):
        t = tail[i]
        if t == "":
            i += 1
            continue
        if t.startswith('"'):
            joined = " ".join(tail[i:])
            a, b = joined.find('"'), joined.rfind('"')
            node["text"] = joined[a + 1:b] if b > a else joined[a + 1:]
            break
        if t.startswith("rect="):
            t = t[5:]
        if GEOM.match(t):
            node["rect_xy"] = tuple(int(v) for v in t.split(","))
            if i + 1 < len(tail) and SIZE.match(tail[i + 1]):
                node["rect_wh"] = tuple(int(v) for v in tail[i + 1].split("x"))
                i += 1
        elif re.match(r"^\d+[a-z]$", t):
            node["counts"][t[-1]] = int(t[:-1])
        elif t in ("^", "!", "~", "#", "more", "unstated"):
            node["marks"].append(t)
        elif "=" in t:
            k, _, v = t.partition("=")
            node[k] = v
        else:
            node["marks"].append(t)
        i += 1
    return node


class See:
    """The stateful wrapper: remembers rev and gen, so the caller thinks in screens, not numbers."""

    def __init__(self, link):
        self.link = link
        self.rev = None
        self.gen = None
        self.banner = None

    def hello(self):
        out = self.link.request("hello")
        header, nodes, notes = parse(out)
        self.banner = header.get("banner", out)
        if "rev" in header:
            self.rev = header["rev"]
        return out

    def _absorb(self, header):
        if "rev" in header:
            self.rev = header["rev"]
        if "gen" in header:
            self.gen = header["gen"]

    def describe(self):
        out = self.link.request("see")
        header, nodes, notes = parse(out)
        self._absorb(header)
        return header, nodes, notes, out

    def drill(self, wid, lines=None):
        req = "see %s" % wid if lines is None else "see %s %d" % (wid, lines)
        out = self.link.request(req)
        header, nodes, notes = parse(out)
        self._absorb(header)
        return header, nodes, notes, out

    def since(self, rev=None):
        rev = self.rev if rev is None else rev
        out = self.link.request("see since=%d" % rev)
        header, nodes, notes = parse(out)
        self._absorb(header)
        return header, nodes, notes, out

    def resync(self, timeout=None):
        """Drain an answer that arrived after its request timed out. Returns the late answer or "".
        Every reading after a timeout is off by one answer until this is done."""
        return self.link.resync(ACT_TIMEOUT if timeout is None else timeout)

    def journal(self, n=None):
        out = self.link.request("journal" if n is None else "journal %d" % n)
        header, nodes, notes = parse(out)
        self._absorb(header)
        return header, nodes, notes, out

    def act(self, wid, verb, arg=None):
        """An action, with the generation the caller last read. The service refuses an action aimed
        at a screen that has moved; that refusal comes back as a refusal."""
        req = "act %s %s" % (wid, verb)
        if arg is not None:
            req += " " + str(arg)
        if self.gen is not None:
            req += " v=%d" % self.gen
        try:
            out = self.link.request(req, timeout=ACT_TIMEOUT)
        except SeeError as e:
            raise SeeError("%s\nAN ACT THAT TIMED OUT IS NOT AN ACT THAT FAILED: the guest writes its "
                           "answer after it dispatches, so a slow answer means it is inside the open, "
                           "not that the click was refused - THE CLICK MAY STILL HAVE LANDED. Ask "
                           "`journal` and `see` (after resync()) "
                           "before anything else, and never simply retry - a retried click is a second "
                           "click, and on a control that toggles it undoes the first." % e)
        return out

    def read_greeting(self, timeout=3.0):
        """Read a banner the guest sends before any request, if it sends one. An image that greets on
        ESTAB is telling the host the link is up; an image that does not is silent and this returns
        None. Neither answer is an error."""
        self.s.settimeout(timeout)
        buf = b""
        try:
            while True:
                chunk = self.s.recv(65536)
                if not chunk:
                    return None
                buf += chunk
                lines = buf.decode("utf-8", "replace").split("\n")
                for i, ln in enumerate(lines[:-1]):
                    if ln.strip() == ".":
                        return "\n".join(lines[:i])
        except (socket.timeout, OSError):
            return None

    def close(self):
        self.link.close()


def as_json(header, nodes, notes, out, raw=False):
    doc = {"header": header, "nodes": nodes, "notes": notes,
           "chars": len(out), "tokens_estimate": tokens(out)}
    if raw:
        doc["raw"] = out
    return doc


def emit(text, header, nodes, notes, out, want_json, raw=False):
    if want_json:
        print(json.dumps(as_json(header, nodes, notes, out, raw), indent=1))
    else:
        print(out)
        sys.stderr.write("[see] %d chars, ~%d tokens (estimate)\n" % (len(out), tokens(out)))


def session(see, want_json):
    """A whole task in the smallest number of requests that answers it, and it is the real task: read
    the desktop, open an app by name, read what appeared, drill into the region that has text, move it
    by name, and read what changed. Every step is recorded because this transcript is what an agent's
    bill is computed from."""
    steps = []
    steps.append(("hello", see.hello()))
    header, nodes, notes, out = see.describe()
    steps.append(("see", out))
    ids = [n["id"] for n in nodes]
    target = "dock:browser" if "dock:browser" in ids else next((i for i in ids if i.startswith("dock:")), None)
    if target is not None:
        steps.append(("act %s click" % target, see.act(target, "click")))
        header, nodes, notes, out = see.describe()
        steps.append(("see", out))
    elif not any(n["kind"] == "w" for n in nodes):
        raise SeeError("no dock icon and no window in the description (%d nodes): nothing to open or "
                       "read by name: %r" % (len(nodes), out[:300]))
    header, nodes, notes, out = see.describe()
    steps.append(("see", out))
    region = next((n for n in nodes if n["kind"] == "r" and n.get("counts", {}).get("t")), None)
    if region is None:
        region = next((n for n in nodes if n["kind"] == "r"), None)
    if region is not None:
        header, nodes, notes, out = see.drill(region["id"], 12)
        steps.append(("see %s 12" % region["id"], out))
        before = see.rev
        steps.append(("act %s key pagedown" % region["id"], see.act(region["id"], "key", "pagedown")))
        header, nodes, notes, out = see.since(before)
        steps.append(("see since=%d" % before, out))
    total = sum(len(t) for _, t in steps)
    if want_json:
        print(json.dumps({"steps": [{"request": r, "answer": a} for r, a in steps],
                          "chars": total, "tokens_estimate": tokens("".join(t for _, t in steps))}, indent=1))
    else:
        for r, a in steps:
            print(">>> " + r)
            print(a)
        print("[see] whole task: %d chars, ~%d tokens (estimate)" % (total, tokens("".join(t for _, t in steps))))


def main(argv=None):
    ap = argparse.ArgumentParser(description="Drive Blanket OS by name, from outside it.")
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--connect", metavar="HOST:PORT", help="a listener that already holds the guest link")
    g.add_argument("--listen", metavar="HOST:PORT", help="wait for the guest to dial in")
    ap.add_argument("--wait", type=float, default=180.0, help="how long to wait for the guest's dial")
    ap.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--raw", action="store_true", help="include the raw text in --json output")
    ap.add_argument("--greet", type=float, default=0.0, metavar="SECONDS",
                    help="wait this long for the guest's own banner before the first request (an "
                         "image that greets on ESTAB sends one; the broker consumes it for you)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("hello")
    sub.add_parser("describe")
    d = sub.add_parser("drill"); d.add_argument("id"); d.add_argument("--lines", type=int)
    s = sub.add_parser("since"); s.add_argument("rev", type=int, nargs="?")
    a = sub.add_parser("act"); a.add_argument("id"); a.add_argument("verb"); a.add_argument("arg", nargs="?")
    j = sub.add_parser("journal"); j.add_argument("n", type=int, nargs="?")
    sub.add_parser("session")
    rs = sub.add_parser("resync", help="drain an answer that arrived after its request timed out")
    rs.add_argument("--wait", type=float, default=ACT_TIMEOUT, dest="rwait")
    ns = ap.parse_args(argv)

    if ns.connect:
        host, _, port = ns.connect.rpartition(":")
        link = Link.connect(host or "127.0.0.1", int(port), ns.timeout)
    else:
        host, _, port = ns.listen.rpartition(":")
        link = Link.listen(host or "0.0.0.0", int(port), ns.wait, ns.timeout)
        sys.stderr.write("[see] the guest dialled from %s\n" % link.peer)
    see = See(link)
    if ns.greet > 0:
        banner = link.read_greeting(ns.greet)
        if banner:
            sys.stderr.write("[see] the guest greeted: %s\n" % banner.splitlines()[0][:80])
            see.banner = banner
        else:
            sys.stderr.write("[see] no greeting in %gs: this image does not speak first, or the link "
                             "is not up yet\n" % ns.greet)
    try:
        if ns.cmd == "session":
            session(see, ns.json)
            return 0
        if ns.cmd == "resync":
            late = see.resync(ns.rwait)
            if late is None:
                sys.stderr.write("[see] nothing is owed; the stream is in step\n")
                return 0
            sys.stderr.write("[see] drained a late answer (%d chars):\n%s\n" % (len(late), late))
            return 0
        if ns.cmd == "hello":
            out = see.hello()
            emit(out, {"banner": see.banner}, [], [], out, ns.json, ns.raw)
            return 0
        if ns.cmd == "describe":
            header, nodes, notes, out = see.describe()
        elif ns.cmd == "drill":
            header, nodes, notes, out = see.drill(ns.id, ns.lines)
        elif ns.cmd == "since":
            header, nodes, notes, out = see.since(ns.rev)
        elif ns.cmd == "journal":
            header, nodes, notes, out = see.journal(ns.n)
        elif ns.cmd == "act":
            out = see.act(ns.id, ns.verb, ns.arg)
            header, nodes, notes = parse(out)
            if notes and notes[0].startswith("err"):
                emit(out, header, nodes, notes, out, ns.json, ns.raw)
                return 3
            return (emit(out, header, nodes, notes, out, ns.json, ns.raw) or 0)
        else:
            ap.error("unknown command")
            return 2
        emit(out, header, nodes, notes, out, ns.json, ns.raw)
        return 0
    except SeeError as e:
        sys.stderr.write("[see] %s\n" % e)
        return 4
    except SeeDown as e:
        sys.stderr.write("[see] link down: %s\n" % e)
        return 5
    finally:
        see.close()


if __name__ == "__main__":
    sys.exit(main())
