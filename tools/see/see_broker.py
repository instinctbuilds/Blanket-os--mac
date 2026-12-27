#!/usr/bin/env python3
"""see_broker - the stable endpoint an agent connects to, with the guest dialling whenever it likes.

WHY THIS EXISTS. Blanket See is always on, so the guest dials the host on port 7717 with nothing
pressed. That makes the guest the client and the host the listener - which is the wrong shape for
an agent: an agent wants a port it can connect to at any moment, whether or not the guest happens
to be dialled right now, and it wants one answer per request rather than a link it has to own.

So the host runs two sockets and this process is the seam between them:
  0.0.0.0:7717   the guest dials here (the protocol the OS already speaks, unchanged)
  127.0.0.1:7719 agents connect here (the SAME line protocol, so see_client.py and see_mcp.py
                 need to know nothing about the guest's side)

WHAT IT ADDS, and each one is a defect an agent would otherwise hit:
- ONE REQUEST AT A TIME. The guest serves one request per frame, so two agents interleaving lines on
  one link would corrupt each other's answers. Requests are serialised here, with a queue wait that
  is reported rather than hidden.
- AN ANSWER WHEN THERE IS NO GUEST. With no link, an agent gets "err no guest link" terminated like
  any other answer, in milliseconds, instead of a connect error it has to interpret.
- A TIMEOUT THAT NAMES THE GUEST. A request the guest never answers returns "err no answer ...",
  which is a fact about the guest's link, not about the agent's code.
- status, answered by the broker itself, so an agent can tell "the OS is not running" from "the OS
  is running and my request was wrong". Those two failures need different fixes.

NOT THIS PROCESS'S JOB: redialling the guest. The guest's redial after a dropped link is a measured
negative in the tree (it connects once), so this broker reports a dropped link honestly and waits
for a new dial. It does not pretend a dead session is alive.

usage:
  see_broker.py [--guest-port 7717] [--agent-port 7719] [--bind-guest 0.0.0.0]
                [--bind-agent 127.0.0.1] [--timeout 25] [--quiet]
  then:  see_client.py --connect 127.0.0.1:7719 describe
         see_client.py --connect 127.0.0.1:7719 status
"""
import argparse, json, os, select, socket, sys, threading, time

TERM = b"."


def log(quiet, msg):
    if not quiet:
        sys.stderr.write("[broker] %s\n" % msg)
        sys.stderr.flush()


class GuestLink:
    """The guest's dialled connection. One request at a time; answers framed by a lone dot."""

    def __init__(self, sock, peer, timeout, quiet, entry=None):
        self.s, self.peer, self.timeout, self.quiet = sock, peer, timeout, quiet
        self.lock = threading.Lock()
        self.down = False
        self.requests = 0
        self.bytes_in = 0
        self.spoke = False          # did it ever complete a request/answer? "arrived" is not "spoke"
        # THE LINK OWES AN ANSWER (2026-12-26, act row). A request that timed out was still sent, and
        # the guest answers it when it finishes - so the next agent's request would read that late
        # answer as its own, and every reading after it would be off by one answer, silently. On a
        # shared link that is worse than on a private one: the wrong answer goes to a DIFFERENT agent.
        # When this holds a request line, the next request drains it before sending anything.
        self.owed = None
        self.closed_at = None
        self.entry = entry
        self.connected_at = time.time()

    def read_answer(self, timeout):
        """Read one answer and nothing else. The guest may speak first: an image that greets on ESTAB
        sends its banner before any request, and a host that is not reading for it would take that
        banner as the answer to its first request."""
        with self.lock:
            if self.down:
                return None
            text, err = self._read(timeout, count=False)
            return None if err else text

    def request(self, line, timeout=None):
        with self.lock:
            if self.down:
                return None, "err no guest link (the guest's connection closed)"
            if self.owed is not None and not self._drain(timeout):
                return None, ("err the guest still owes the answer to %r, which timed out; this "
                              "request was NOT sent, because a late answer would be handed to the "
                              "wrong agent" % self.owed)
            try:
                self.s.sendall(line.encode() + b"\n")
            except OSError as e:
                self.down = True
                return None, "err link down on send: %s" % e
            self.owed = line          # cleared below when the answer lands
            body, err = self._read(timeout)
            if not err:
                self.owed = None
            return body, err

    def _read(self, timeout, count=True):
        if True:
            buf = b""
            self.s.settimeout(timeout or self.timeout)
            while True:
                try:
                    chunk = self.s.recv(65536)
                except socket.timeout:
                    return None, ("err no answer from the guest within %gs - it is not polling its "
                                  "link, the frame it answers on never came, or it is inside a "
                                  "dispatch that opens an app. This link now owes that answer and "
                                  "the next request drains it first"
                                  % (timeout or self.timeout))
                except OSError as e:
                    self.down = True
                    return None, "err link down on recv: %s" % e
                if not chunk:
                    self.down = True
                    self.closed_at = time.time()
                    return None, "err the guest closed the link mid-answer"
                buf += chunk
                self.bytes_in += len(chunk)
                lines = buf.decode("utf-8", "replace").split("\n")
                for i, ln in enumerate(lines[:-1]):
                    if ln.strip() == ".":
                        if count:
                            self.requests += 1
                        self.spoke = True
                        return "\n".join(lines[:i]), None
                if len(buf) > (8 << 20):
                    return None, "err answer passed 8 MiB without a terminator"


    def _drain(self, timeout):
        """Read and discard the answer this link still owes. True when the stream is back in step."""
        owed = self.owed
        self.owed = None
        body, err = self._read(timeout, count=False)
        if err and not self.down:
            self.owed = owed          # nothing arrived; still owed, and the next caller tries again
            return False
        if not self.quiet and body is not None:
            sys.stderr.write("[broker] drained a late answer to %r (%d chars); it was not handed to "
                             "anyone\n" % (owed, len(body)))
        return True


class Broker:
    def __init__(self, a):
        self.a = a
        self.guest = None
        self.guest_lock = threading.Lock()
        # WHO IS ATTACHED (2026-12-26, connect-flow row). An agent client is a process that speaks this
        # port; its identity is what its MCP client told us at initialize, and see_mcp.py forwards that
        # as one line ("agent <name> <version>") before its first request. Kept per connection so an
        # agent that goes away takes its name with it, and a second agent is visible as a second entry.
        self.agents = {}
        self.agents_lock = threading.Lock()
        self.agent_ls = None
        self.attempts = []            # every connection to the guest port, spoke or not
        self.greeting = None          # the banner the guest sent unprompted, if it sent one
        self.ready = False            # a request may be forwarded to this link
        self.turn = threading.Lock()          # one agent request through the guest at a time
        self.dials = 0

    # ---- the guest side -------------------------------------------------------------------
    def guest_listener(self):
        ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        ls.bind((self.a.bind_guest, self.a.guest_port))
        ls.listen(4)
        log(self.a.quiet, "guest listener on %s:%d" % (self.a.bind_guest, self.a.guest_port))
        while True:
            s, peer = ls.accept()
            s.settimeout(self.a.timeout)
            with self.guest_lock:
                # THE COUNT MOVES WITH THE STATE, inside the lock: a status read between the count and
                # the reset would report a new dial with the previous connection's readiness, and a
                # caller that trusts it sends a request into a handshake that has not finished.
                self.dials += 1
                entry = {"n": self.dials, "peer": "%s:%d" % peer, "at": time.time(), "replaced": False}
                if self.guest is not None and not self.guest.down:
                    self.guest.down = True
                    entry["replaced"] = True
                self.attempts.append(entry)
                g = GuestLink(s, peer, self.a.timeout, self.a.quiet, entry)
                self.guest = g
                self.greeting = None
                self.ready = False
            log(self.a.quiet, "connection #%d from %s:%d" % (self.dials, peer[0], peer[1]))
            # THE GUEST MAY SPEAK FIRST, and this runs in its own thread so a slow or silent guest
            # cannot hold the accept loop: an agent asking meanwhile gets a named "not ready", not a
            # queue behind a handshake.
            threading.Thread(target=self.greet_then_ready, args=(g,), daemon=True).start()

    def greet_then_ready(self, g):
        greet = None
        if self.a.silent:
            # A QUIET HOST, FOR THE MEASUREMENT: never send, keep reading, and say once a minute that
            # nothing has come. If the guest's own handshake completes it greets; if it never does,
            # this says so with the guest's console as the other half of the evidence.
            deadline = time.time() + 600
            while time.time() < deadline:
                greet = g.read_answer(30.0)
                if greet is not None or g.down:
                    break
                log(self.a.quiet, "silent host: still nothing from the guest after %.0fs, and nothing "
                                  "has been sent to it" % (time.time() - (deadline - 600)))
            if greet is None:
                with self.guest_lock:
                    if self.guest is g:
                        self.ready = False
                return
        elif self.a.greet_wait > 0:
            greet = g.read_answer(self.a.greet_wait)
        with self.guest_lock:
            if self.guest is not g:
                return                      # a newer dial replaced this one; its own thread decides
            if greet is not None and greet.strip().startswith("SEE "):
                self.greeting = greet
                log(self.a.quiet, "greeting: %s" % greet.splitlines()[0][:80])
            elif greet is None:
                if self.a.silent:
                    log(self.a.quiet, "silent host: the guest has not greeted and nothing was sent to "
                                      "it. If its console shows no 'link up', its handshake did not "
                                      "complete with a quiet peer, and the fault is not the host's greeting.")
                    return
                log(self.a.quiet, "no greeting within %gs; forwarding anyway (an image that does not "
                                  "speak first)" % self.a.greet_wait)
            self.ready = True

    def guest_ready(self):
        with self.guest_lock:
            return self.guest is not None and not self.guest.down and self.ready

    # ---- the agent side -------------------------------------------------------------------
    def serve_agent(self, conn, peer):
        try:
            while True:
                line = read_line(conn)
                if line is None:
                    return
                if not line.strip():
                    continue
                if line.strip().startswith("agent "):
                    # THE NAME IS THE AGENT'S OWN, VERBATIM (2026-12-26). This line used to be split on
                    # spaces, so a clientInfo of "Claude Code" had to be sent with the space replaced -
                    # the listener editing the name it was told. The announce carries JSON now, so a
                    # name with spaces arrives as it was given, and the plain form is still accepted.
                    rest = line.strip()[6:].strip()
                    name, ver = "", ""
                    if rest.startswith("{"):
                        try:
                            j = json.loads(rest)
                            name = str(j.get("name") or "")
                            ver = str(j.get("version") or "")
                        except ValueError:
                            pass
                    if not name:
                        parts = rest.split(None, 1)
                        name = parts[0] if parts else "an agent"
                        ver = parts[1] if len(parts) > 1 else ""
                    if not name:
                        name = "an agent"
                    with self.agents_lock:
                        self.agents[id(conn)] = {"name": name, "version": ver,
                                                 "since": time.time(),
                                                 "peer": "%s:%d" % peer}
                    log(self.a.quiet, "agent attached: %s %s from %s:%d" % (name, ver, peer[0], peer[1]))
                    send_answer(conn, "ok attached name=%s version=%s" % (name, ver))
                    continue
                if line.strip() in ("status", "see:status"):
                    body = self.status()
                elif line.strip() in ("dials", "see:dials"):
                    body = self.dials_report()
                elif not self.guest_ready():
                    with self.guest_lock:
                        have_link = self.guest is not None and not self.guest.down
                    if have_link:
                        # A REQUEST THAT ARRIVES DURING A HANDSHAKE WAITS, IT IS NOT REFUSED. The
                        # guest is not ready to be spoken to yet; the caller's request is valid and
                        # the wait is bounded. This is the host half of "do not speak before the
                        # guest does": the agent sees a slightly slower answer, never a reset.
                        waited = 0.0
                        while waited < (self.a.greet_wait + 2.0) and not self.guest_ready():
                            time.sleep(0.05)
                            waited += 0.05
                        if self.guest_ready():
                            with self.turn:
                                with self.guest_lock:
                                    g = self.guest
                                body, err = g.request(line, self._window(line))
                                if err:
                                    body = err
                            send_answer(conn, body)
                            continue
                        body = ("err guest link not ready: the connection is up but the guest has not "
                                "greeted yet. A request sent now would arrive before its handshake "
                                "finished and the guest would reset it.")
                    else:
                        body = ("err no guest link: nothing has dialled %s:%d yet (dials so far: %d). "
                                "The OS is not running, or its see link never came up."
                                % (self.a.bind_guest, self.a.guest_port, self.dials))
                else:
                    with self.turn:
                        with self.guest_lock:
                            g = self.guest
                        body, err = g.request(line, self._window(line))
                        if err:
                            body = err
                send_answer(conn, body)
        except OSError:
            pass
        finally:
            with self.agents_lock:
                who = self.agents.pop(id(conn), None)
            if who:
                log(self.a.quiet, "agent detached: %s %s" % (who["name"], who["version"]))
            try:
                conn.close()
            except OSError:
                pass

    def _window(self, line):
        """How long this request may take. An act's answer comes after the dispatch, and a dispatch
        that opens an app can run a page fetch inside the call, so it gets its own window."""
        return self.a.act_timeout if line.split(" ", 1)[0] == "act" else self.a.timeout

    def dials_report(self):
        """Every connection to the guest port, whether or not it ever spoke. "Nothing arrived" and
        "something arrived and went away" are different findings and must not read the same."""
        with self.guest_lock:
            attempts = list(self.attempts)
            g = self.guest
        if not attempts:
            return ("dials 0: nothing has ever connected to %s:%d. Not a connection that failed - "
                    "no connection was made." % (self.a.bind_guest, self.a.guest_port))
        out = ["dials %d: %d connection(s) to %s:%d"
               % (len(attempts), len(attempts), self.a.bind_guest, self.a.guest_port)]
        for e in attempts:
            link = g if (g is not None and g.entry is e) else None
            if link is None:
                out.append("dial %d peer=%s at=+%.1fs spoke=unknown (superseded)"
                           % (e["n"], e["peer"], e["at"] - attempts[0]["at"]))
                continue
            state = "closed" if link.down else "open"
            out.append("dial %d peer=%s at=+%.1fs spoke=%s state=%s requests=%d bytes_in=%d%s"
                       % (e["n"], e["peer"], e["at"] - attempts[0]["at"],
                          "yes" if link.spoke else "no", state, link.requests, link.bytes_in,
                          " (it replaced an open link)" if e.get("replaced") else ""))
        return "\n".join(out)

    def status(self):
        with self.guest_lock:
            g = self.guest
        if g is None:
            return "err no guest link (dials so far: %d)" % self.dials
        state = "down" if g.down else "up"
        with self.agents_lock:
            who = list(self.agents.values())
        att = ("%s %s" % (who[0]["name"], who[0]["version"])).strip() if who else "none"
        return ("ok status guest=%s peer=%s:%d dials=%d requests=%d up_for=%.1fs ready=%s greeting=%s"
                " agents=%d attached=%s"
                % (state, g.peer[0], g.peer[1], self.dials, g.requests,
                   time.time() - g.connected_at,
                   "yes" if (self.ready and not g.down) else "no",
                   ("yes " + (self.greeting.splitlines()[0][:60] if self.greeting else "")) if self.greeting else "no",
                   len(who), att))

    def _link_state(self, g):
        """IS THE GUEST STILL THERE, ASKED NOW RATHER THAN REMEMBERED (2026-12-26, connect-flow row).
        The link used to be discovered dead only when a request failed, so a state() between the drop
        and the next request said "attached" about an OS that was gone - and the app, which owns no
        fact about the guest, had no way to tell. select() says whether the socket is readable; a
        readable socket whose peek returns nothing is EOF, which is the peer closing. Nothing is
        consumed, so a real answer waiting for its reader is untouched.
        THE LIMIT, stated: a peer that vanishes without closing (a machine killed mid-connection)
        reads as alive here. Telling that apart needs a keepalive, and a field that says "up" for it
        is the same overclaim this method exists to remove - so it says "up" only for a socket that
        has neither closed nor failed, and the app draws what it is given."""
        if g.down:
            return "down"
        try:
            r, _, _ = select.select([g.s], [], [], 0)
            if not r:
                return "up"
            if g.s.recv(1, socket.MSG_PEEK):
                return "up"          # bytes waiting: the peer is there
        except OSError:
            g.down = True
            return "down"
        g.down = True
        return "down"

    def state(self):
        """WHAT THE APP SHOWS (2026-12-26, connect-flow row). Four states and no more, because each one
        is a different thing to tell a person:
          waiting  nothing has dialled from the OS yet - it is not running, or its link never came up
          dialling something dialled and the handshake has not finished
          ready    the OS is attached and no agent has spoken yet
          attached an agent has identified itself and is driving the OS
        "off" is the fifth and it is the app's own state, not this process's: when the listener is
        stopped the process exits, so a caller that gets no answer knows it is off."""
        with self.guest_lock:
            g = self.guest
        with self.agents_lock:
            who = list(self.agents.values())
        link = None
        if g is not None:
            link = self._link_state(g)
        if who:
            st = "attached"
        elif g is None or link == "down":
            st = "waiting"
        elif not self.ready:
            st = "dialling"
        else:
            st = "ready"
        return {"state": st,
                "agents": len(who),
                "agent": ({"name": who[0]["name"], "version": who[0]["version"],
                           "since": round(who[0]["since"], 1), "peer": who[0]["peer"]} if who else None),
                "guest": (None if g is None else {"peer": "%s:%d" % (g.peer[0], g.peer[1]),
                                                  "up_for": round(time.time() - g.connected_at, 1),
                                                  "requests": g.requests,
                                                  "link": link}),
                "guest_ever": self.dials > 0,
                "dials": self.dials}

    def control_server(self):
        """THE APP'S HANDLE ON THIS PROCESS. A unix socket, so it is reachable by a program on this Mac
        and by nothing off it. One line in, one JSON line out; `stop` ends the connection the way the
        person asked for it to end."""
        path = self.a.control_socket
        try:
            os.unlink(path)
        except OSError:
            pass
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.bind(path)
        s.listen(4)
        log(self.a.quiet, "control socket %s" % path)
        while True:
            try:
                conn, _ = s.accept()
            except OSError:
                return
            try:
                line = (read_line(conn) or "").strip()
                if line in ("status", "state"):
                    conn.sendall((json.dumps(self.state()) + "\n").encode())
                elif line in ("stop", "end", "disconnect"):
                    conn.sendall(b'{"ok": true, "state": "off"}\n')
                    conn.close()
                    log(self.a.quiet, "control: end requested - closing the agent port and the guest "
                                      "link; the OS will dial again and be refused")
                    self.stop()
                    return
                else:
                    conn.sendall(b'{"err": "unknown control line: status, stop"}\n')
            except OSError:
                pass
            try:
                conn.close()
            except OSError:
                pass

    def stop(self):
        """END THE CONNECTION, FROM THE MAC SIDE. The OS has no off switch by design (his 23 Dec
        instruction), so what this can do is stop listening: the agent port closes, the guest link
        closes, and the OS's next dial is refused at the socket. It keeps dialling - the gap backs off
        to thirty seconds - which is why the app shows "not attached" rather than "off"."""
        with self.guest_lock:
            g = self.guest
        if g is not None:
            try:
                g.s.close()
            except OSError:
                pass
            g.down = True
        try:
            if self.agent_ls is not None:
                self.agent_ls.close()
        except OSError:
            pass
        try:
            os.unlink(self.a.control_socket)
        except OSError:
            pass
        os._exit(0)

    def agent_listener(self):
        ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        ls.bind((self.a.bind_agent, self.a.agent_port))
        ls.listen(8)
        self.agent_ls = ls
        log(self.a.quiet, "agents connect on %s:%d" % (self.a.bind_agent, self.a.agent_port))
        while True:
            conn, peer = ls.accept()
            threading.Thread(target=self.serve_agent, args=(conn, peer), daemon=True).start()

    def run(self):
        threading.Thread(target=self.guest_listener, daemon=True).start()
        if self.a.control_socket:
            threading.Thread(target=self.control_server, daemon=True).start()
        self.agent_listener()


def read_line(conn):
    buf = b""
    while True:
        try:
            c = conn.recv(1)
        except OSError:
            return None
        if not c:
            return None
        if c == b"\n":
            return buf.decode("utf-8", "replace").rstrip("\r")
        if len(buf) > 8192:
            return None
        buf += c


def send_answer(conn, body):
    if body is None:
        body = "err no answer"
    conn.sendall(body.encode() + b"\n" + TERM + b"\n")


def main(argv=None):
    ap = argparse.ArgumentParser(description="The stable endpoint for Blanket See.")
    ap.add_argument("--guest-port", type=int, default=7717)
    ap.add_argument("--agent-port", type=int, default=7719)
    ap.add_argument("--bind-guest", default="0.0.0.0")
    ap.add_argument("--bind-agent", default="127.0.0.1")
    ap.add_argument("--timeout", type=float, default=25.0)
    ap.add_argument("--act-timeout", type=float, default=90.0,
                    help="the window for an act: its answer comes after the dispatch, and a dispatch "
                         "that opens an app can run a page fetch inside the call")
    ap.add_argument("--control-socket", default="",
                    help="a unix socket the app talks to: `status` returns one JSON line, `stop` ends "
                         "the connection and exits")
    ap.add_argument("--quiet", action="store_true")
    ap.add_argument("--greet-wait", type=float, default=3.0,
                    help="seconds to wait for the guest's own banner after it dials; 0 disables")
    ap.add_argument("--silent", action="store_true",
                    help="accept the guest's dial and never send anything until it greets. This is the "
                         "measurement, not a mode for agents: it tells you whether the guest's own "
                         "handshake completes with a host that stays quiet")
    a = ap.parse_args(argv)
    if a.silent:
        a.quiet = False
    try:
        Broker(a).run()
    except KeyboardInterrupt:
        return 0
    except OSError as e:
        sys.stderr.write("[broker] cannot bind: %s\n" % e)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
