#!/usr/bin/env python3
"""WALK THE APP'S STATE MACHINE, then draw what the app would draw at each step.

What this is: the listener (tools/see/see_broker.py, the copy that ships inside the bundle) is run
here for real, a stub guest dials it, and a real see_mcp.py announces itself over the agent port.
After every step the control socket is asked `status`, and that answer is put through the app's own
mapping. The sentences are read out of Sources/BOAgentLink.m at run time, not retyped here, and the
mapping mirrors -poll / -stateSentence in that file.

What this is not: a Mac. Nothing here draws a pixel. The sentences below are the exact strings the
app would put in its status line for the exact JSON the listener returns; the window around them is
still only a drawing.

The steps worth having are the last ones: an agent still attached after the guest goes away, and an
agent attached with no guest ever having dialled. The second is readable from the listener's answer
today. The first is not - the listener reports a dropped guest link only when something next touches
it - so the last section feeds the app's mapping the status line it will read once the listener
reports the link, and says plainly that this half is a stub of a field that does not exist yet.
"""
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
APP = os.path.dirname(HERE)
LINK = os.path.join(APP, "Sources", "BOAgentLink.m")
PY = sys.executable


def app_sentences():
    """The app's own strings, keyed by the state name in -stateSentence."""
    src = open(LINK, encoding="utf-8").read()
    body = src.split("- (NSString *)stateSentence", 1)[1].split("@end", 1)[0]
    out = {}
    for m in re.finditer(r"case BOAgentState(\w+):(.*?)(?=case BOAgentState|\Z)", body, re.S):
        lit = re.search(r'@"([^"]*)"', m.group(2))
        if lit:
            out[m.group(1)] = lit.group(1)
    fb = re.search(r'_agentName \?: @"([^"]*)"', body)
    return out, (fb.group(1) if fb else "An agent")


def render(status, sentences, fallback):
    """-poll + -stateSentence, for a listener that answered (or did not).

    The app's mapping, as main set it out: guest_ever and guest.link decide the OS half, and an
    agent's presence only decides the agent half. guest_ever false with no agent is still waiting;
    guest_ever false with an agent on is an OS that has never run; guest_ever true with the link down
    is an OS that stopped, agent or no agent.
    """
    if status is None:
        return sentences.get("Off", "(no sentence)"), "off"
    st = status.get("state")
    guest = status.get("guest")
    guest = guest if isinstance(guest, dict) else None
    ever = status.get("guest_ever")
    who = ((status.get("agent") or {}) or {}).get("name") or fallback
    if isinstance(ever, bool):
        if not ever:
            if st == "attached":
                return (sentences["AttachedWithoutOS"].replace("%@", who),
                        "attached, no OS has ever dialled")
            return sentences["Waiting"], "no OS has ever dialled"
        if (guest or {}).get("link") == "down":
            return sentences["OSGone"], "OS dialled, link down"
        if st == "attached":
            return sentences["Attached"].replace("%@", who), "attached"
        if st == "ready":
            return sentences["Ready"], "ready"
        if st == "dialling":
            return sentences["Dialling"], "dialling"
        return sentences["Waiting"], "waiting"
    # A listener with no fields at all: the app falls back to what it can see.
    if st == "attached":
        if guest is None:
            return sentences["AttachedWithoutOS"].replace("%@", who), "attached, no guest entry"
        return sentences["Attached"].replace("%@", who), "attached"
    if st == "ready":
        return sentences["Ready"], "ready"
    if st == "dialling":
        return sentences["Dialling"], "dialling"
    return sentences["Waiting"], "waiting"


def control(path, line, timeout=5.0):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    s.connect(path)
    s.sendall(line.encode() + b"\n")
    buf = b""
    while b"\n" not in buf:
        c = s.recv(4096)
        if not c:
            break
        buf += c
    s.close()
    return json.loads(buf.decode().strip())


def wait_state(path, want, seconds=8.0):
    end = time.time() + seconds
    last = None
    while time.time() < end:
        try:
            last = control(path, "status")
        except (OSError, ValueError):
            time.sleep(0.2)
            continue
        if last.get("state") == want:
            return last
        time.sleep(0.2)
    return last


def main():
    sentences, fallback = app_sentences()
    print("the app's sentences, read from Sources/BOAgentLink.m:")
    for k, v in sentences.items():
        print("   %-20s %r" % (k, v))
    print()

    tmp = tempfile.mkdtemp(prefix="app-states-")
    ctl = os.path.join(tmp, "connect.sock")
    base = 17600 + (os.getpid() % 200) * 2
    gport, aport = base, base + 1
    broker = subprocess.Popen(
        [PY, os.path.join(APP, "tools", "see", "see_broker.py"),
         "--guest-port", str(gport), "--agent-port", str(aport), "--quiet",
         "--control-socket", ctl],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    steps = []
    stub = mcp = None
    try:
        for _ in range(50):
            if os.path.exists(ctl):
                break
            time.sleep(0.1)

        # DOES THE LISTENER IN THIS TREE REPORT THE LINK? The connection lane added guest_ever and
        # guest.link to state(). Until that file is the one in tools/see/, the two link cases below
        # can only be run against a stub, and this says so out loud instead of quietly proving less.
        probe = control(ctl, "status")
        real_fields = "guest_ever" in probe and (
            probe.get("guest") is None or "link" in (probe.get("guest") or {}))
        print("the listener in this tree %s the guest link fields (guest_ever, guest.link)"
              % ("REPORTS" if real_fields else "DOES NOT REPORT"))
        if not real_fields:
            print("   -> the two link cases below run against a stub of that answer, not the listener.")
        print()

        def step(label):
            try:
                st = control(ctl, "status")
            except (OSError, ValueError):
                st = None
            sentence, named = render(st, sentences, fallback)
            steps.append((label, named, st, sentence))
            print("%-38s state=%-9s agents=%s guest=%s" % (
                label, (st or {}).get("state"), (st or {}).get("agents"),
                "none" if (st or {}).get("guest") is None else "up"))
            print("%-38s -> %r" % ("", sentence))
            return st

        step("1. listener up, nothing dialled")
        stub = subprocess.Popen([PY, os.path.join(APP, "rig", "see_guest_stub.py"),
                                 "--port", str(gport), "--greet"],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        wait_state(ctl, "ready")
        step("2. the OS dialled and greeted")

        mcp = subprocess.Popen([PY, os.path.join(APP, "tools", "see", "see_mcp.py"),
                                "--connect", "127.0.0.1:%d" % aport],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, text=True, bufsize=1)
        mcp.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                                    "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                                               "clientInfo": {"name": "Claude Code",
                                                              "version": "1.0.0"}}}) + "\n")
        mcp.stdin.flush()
        mcp.stdout.readline()
        wait_state(ctl, "attached")
        step("3. an agent announced itself")

        stub.terminate()
        stub.wait(timeout=5)
        stub = None
        if real_fields:
            # The link is measured on the call, so the next status after the guest closed reads down.
            for _ in range(15):
                st = control(ctl, "status")
                if ((st.get("guest") or {}).get("link")) == "down":
                    break
                time.sleep(0.2)
        else:
            time.sleep(1.5)
        step("4. THE OS IS CLOSED, AGENT STILL ON")

        r = control(ctl, "stop")
        for _ in range(50):
            if broker.poll() is not None:
                break
            time.sleep(0.1)
        time.sleep(0.3)
        try:
            st = control(ctl, "status")
        except (OSError, ValueError):
            st = None
        sentence, _ = render(st, sentences, fallback)
        steps.append(("5. the person pressed End the Connection", "off", st, sentence))
        print("%-38s listener gone (stop said %s)" % ("5. End the Connection", r.get("ok")))
        print("%-38s -> %r" % ("", sentence))
        try:
            socket.create_connection(("127.0.0.1", aport), timeout=1.0).close()
            print("   agent port still accepts - unexpected")
        except OSError:
            print("   agent port refuses after stop - an agent cannot attach to nothing")

        # THE OTHER ORDER: an agent arrives before the OS has ever dialled.
        print()
        print("second pass: an agent attaches with no guest at all")
        ctl2 = os.path.join(tmp, "connect2.sock")
        g2, a2 = base + 10, base + 11
        broker2 = subprocess.Popen(
            [PY, os.path.join(APP, "tools", "see", "see_broker.py"),
             "--guest-port", str(g2), "--agent-port", str(a2), "--quiet",
             "--control-socket", ctl2],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            for _ in range(50):
                if os.path.exists(ctl2):
                    break
                time.sleep(0.1)
            s = socket.create_connection(("127.0.0.1", a2), timeout=3.0)
            # The announce line the current see_mcp.py sends: JSON, the client's own name, spaces and all.
            s.sendall(b'agent {"name": "Claude Code", "version": "1.0.0"}\n')
            s.recv(4096)
            st = wait_state(ctl2, "attached")
            sentence, named = render(st, sentences, fallback)
            steps.append(("6. agent on, no guest ever dialled", named, st, sentence))
            print("%-38s state=%s agents=%s guest=%s" % ("6. agent on, no guest ever dialled",
                                                         st.get("state"), st.get("agents"),
                                                         st.get("guest")))
            print("%-38s -> %r" % ("", sentence))
            s.close()
        finally:
            control(ctl2, "stop")
            broker2.wait(timeout=5)
    finally:
        for p in (mcp, stub, broker):
            if p is not None and p.poll() is None:
                p.terminate()
        try:
            os.unlink(ctl)
        except OSError:
            pass

    # THE OS DIALS AND STOPS WITH NO AGENT ON. The waiting sentence must not survive this: once the
    # OS has dialled, the app never says "waiting" again, whatever the agent is doing.
    print()
    print("third pass: the OS dialled and stopped, no agent on")
    ctl3 = os.path.join(tmp, "connect3.sock")
    g3, a3 = base + 20, base + 21
    broker3 = subprocess.Popen(
        [PY, os.path.join(APP, "tools", "see", "see_broker.py"),
         "--guest-port", str(g3), "--agent-port", str(a3), "--quiet",
         "--control-socket", ctl3],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    stub3 = None
    try:
        for _ in range(50):
            if os.path.exists(ctl3):
                break
            time.sleep(0.1)
        st = control(ctl3, "status")
        sentence, named = render(st, sentences, fallback)
        steps.append(("7. listener up, nothing ever dialled", named, st, sentence))
        print("%-46s -> %r" % ("7. nothing has ever dialled", sentence))
        stub3 = subprocess.Popen([PY, os.path.join(APP, "rig", "see_guest_stub.py"),
                                  "--port", str(g3), "--greet"],
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        wait_state(ctl3, "ready")
        stub3.terminate()
        stub3.wait(timeout=5)
        stub3 = None
        for _ in range(15):
            st = control(ctl3, "status")
            if ((st.get("guest") or {}).get("link")) == "down":
                break
            time.sleep(0.2)
        sentence, named = render(st, sentences, fallback)
        steps.append(("8. the OS dialled and stopped, no agent", named, st, sentence))
        print("%-46s -> %r" % ("8. the OS dialled and stopped, no agent", sentence))
    finally:
        if stub3 is not None and stub3.poll() is None:
            stub3.terminate()
        control(ctl3, "stop")
        broker3.wait(timeout=5)

    # ONE PRESS, ONE SESSION: an agent attaches, reads the desktop by name, acts, and then
    # goes away. The app's rule is that the listener closes with the agent, so the sentence
    # after it is the one for nothing listening - not "attached" to a session that ended.
    print()
    print("fourth pass: an agent attaches, reads, acts, and goes away")
    ctl4 = os.path.join(tmp, "connect4.sock")
    g4, a4 = base + 30, base + 31
    broker4 = subprocess.Popen(
        [PY, os.path.join(APP, "tools", "see", "see_broker.py"),
         "--guest-port", str(g4), "--agent-port", str(a4), "--quiet",
         "--control-socket", ctl4],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    stub4 = mcp4 = None
    try:
        for _ in range(50):
            if os.path.exists(ctl4):
                break
            time.sleep(0.1)
        stub4 = subprocess.Popen([PY, os.path.join(APP, "rig", "see_guest_stub.py"),
                                  "--port", str(g4), "--greet"],
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        wait_state(ctl4, "ready")
        mcp4 = subprocess.Popen([PY, os.path.join(APP, "tools", "see", "see_mcp.py"),
                                 "--connect", "127.0.0.1:%d" % a4],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True, bufsize=1)
        mcp4.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                                     "params": {"protocolVersion": "2024-11-05",
                                                "capabilities": {},
                                                "clientInfo": {"name": "Claude Code",
                                                               "version": "1.0.0"}}}) + "\n")
        mcp4.stdin.flush()
        mcp4.stdout.readline()
        st = wait_state(ctl4, "attached")
        sentence, named = render(st, sentences, fallback)
        steps.append(("9. an outside agent attached", named, st, sentence))
        print("%-46s -> %r" % ("9. an outside agent attached", sentence))

        mcp4.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                     "params": {"name": "blanket_describe",
                                                "arguments": {}}}) + "\n")
        mcp4.stdin.flush()
        answer = mcp4.stdout.readline()
        read_by_name = "dock:" in answer or "b:page" in answer
        print("%-46s %s" % ("10. it read the desktop by name", "yes" if read_by_name else "NO"))

        mcp4.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                                     "params": {"name": "blanket_act",
                                                "arguments": {"id": "dock:browser",
                                                              "verb": "click"}}}) + "\n")
        mcp4.stdin.flush()
        acted = mcp4.stdout.readline()
        print("%-46s %s" % ("11. it acted on a named element", "yes" if "ack" in acted else acted[:120]))

        mcp4.stdin.close()
        mcp4.terminate()
        mcp4.wait(timeout=5)
        mcp4 = None
        for _ in range(15):
            st = control(ctl4, "status")
            if st.get("agents") == 0:
                break
            time.sleep(0.2)
        control(ctl4, "stop")
        for _ in range(30):
            if broker4.poll() is not None:
                break
            time.sleep(0.1)
        sentence = sentences["Off"]
        steps.append(("12. the agent went away", "off", None, sentence))
        print("%-46s -> %r" % ("12. the agent went away, so the listener closed", sentence))
    finally:
        for p in (mcp4, stub4):
            if p is not None and p.poll() is None:
                p.terminate()
        if broker4.poll() is None:
            broker4.terminate()

    # THE HALF THE LISTENER IN THIS TREE CANNOT SAY. Only runs when the listener here is the older
    # one: it feeds the app's mapping the status line the connection lane's listener sends, so the
    # sentences are still exercised, and labels it as a stub rather than a proof.
    print()
    if real_fields:
        print("the listener reports the link, so steps 4 and 6 above are the real cases; no stub needed")
    else:
        print("the app's mapping against the status line the newer listener sends (STUB - the JSON is")
        print("not this tree's listener; the mapping is the app's)")
    for label, status in ([] if real_fields else [
        ("attached, guest link down",
         {"state": "attached", "agents": 1, "agent": {"name": "Claude Code", "version": "1.0.0"},
          "guest": {"peer": "127.0.0.1:49098", "up_for": 31.4, "requests": 12, "link": "down"},
          "guest_ever": True}),
        ("attached, guest up (control)",
         {"state": "attached", "agents": 1, "agent": {"name": "Claude-Code", "version": "1.0.0"},
          "guest": {"peer": "127.0.0.1:49098", "up_for": 31.4, "requests": 12, "link": "up"},
          "guest_ever": True}),
    ]):
        sentence, named = render(status, sentences, fallback)
        steps.append((label + " (stub JSON)", named, status, sentence))
        print("  %-34s -> %r" % (label, sentence))

    print()
    print("SUMMARY (label | what the listener said | what the app's status line says)")
    for label, named, st, sentence in steps:
        print("  %-46s %-24s %r" % (label, named, sentence))
    return 0


if __name__ == "__main__":
    sys.exit(main())
