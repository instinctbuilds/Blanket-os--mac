#!/usr/bin/env python3
"""see_mcp - Blanket See as a Model Context Protocol server, so an agent connects with a config line.

WHAT AN AGENT DOES WITH THIS. It gets five tools: describe what is on the OS's screen, drill into
one part of it by name, act on something by name, read what changed since a revision, and ask
whether the OS is up at all. The answers are the OS's own text description - no screenshots, no
pixels, no coordinates the agent has to guess.

THE CONFIG LINE, for an agent that speaks MCP over stdio (Claude Code, Hermes, Codex):
  {
    "mcpServers": {
      "blanket-os": {
        "command": "python3",
        "args": ["/path/to/tools/see_mcp.py", "--connect", "127.0.0.1:7719"]
      }
    }
  }
The broker (see_broker.py) is what listens on 7719 and holds the guest's dialled link, so this
server does not care when the guest connected or whether it reconnects.

TRANSPORT: JSON-RPC 2.0 over stdio, one object per line - the stdio transport MCP specifies, with
no dependencies. Tools are listed with a real schema, so an agent can call them without reading
this file.
"""
import argparse, json, sys

import see_client as sc

SERVER_INFO = {"name": "blanket-see", "version": "1.0"}
DEFAULT_PROTOCOL = "2024-11-05"

TOOLS = [
    {
        "name": "blanket_describe",
        "description": ("What is on the Blanket OS screen right now, as text: windows, focus, named "
                        "controls, regions with counts of text runs and images, and the marks that "
                        "matter (^ external text, ! no text, ~ offscreen, more continues). Cheap "
                        "and bounded; a bounded answer says how many nodes it left out."),
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "blanket_drill",
        "description": ("Read one named part of the screen in more detail: a window, a region, or a "
                        "page. Use the id exactly as blanket_describe returned it (for example "
                        "b:page). Optional lines caps how much text comes back."),
        "inputSchema": {
            "type": "object",
            "properties": {"id": {"type": "string"}, "lines": {"type": "integer", "minimum": 1}},
            "required": ["id"],
        },
    },
    {
        "name": "blanket_act",
        "description": ("Act on something by name. verb is click, type or key. For type and key, arg "
                        "is the text or the key name (for example pagedown). The answer carries the "
                        "acknowledgement and then the diff: what actually changed. If nothing "
                        "changed, that is the answer - the thing named may not be an action."),
        "inputSchema": {
            "type": "object",
            "properties": {
                "id": {"type": "string"},
                "verb": {"type": "string", "enum": ["click", "type", "key"]},
                "arg": {"type": "string"},
            },
            "required": ["id", "verb"],
        },
    },
    {
        "name": "blanket_since",
        "description": ("What changed since a revision. Omit rev to use the last revision this "
                        "session read."),
        "inputSchema": {"type": "object", "properties": {"rev": {"type": "integer"}}},
    },
    {
        "name": "blanket_status",
        "description": ("Whether the OS is reachable at all: up, down, how long the guest has been "
                        "linked, how many requests it has answered."),
        "inputSchema": {"type": "object", "properties": {}},
    },
]


class Server:
    def __init__(self, target, timeout):
        self.target = target
        self.timeout = timeout
        self.link = None
        self.see = None

    def attach(self):
        if self.see is not None:
            return self.see
        host, _, port = self.target.rpartition(":")
        self.link = sc.Link.connect(host or "127.0.0.1", int(port), self.timeout)
        self.see = sc.See(self.link)
        return self.see

    def drop(self):
        try:
            if self.link:
                self.link.close()
        except Exception:
            pass
        self.link = self.see = None

    def call(self, name, args):
        if name == "blanket_status":
            return self.raw("status")
        try:
            see = self.attach()
            if name == "blanket_describe":
                header, nodes, notes, out = see.describe()
            elif name == "blanket_drill":
                header, nodes, notes, out = see.drill(args["id"], args.get("lines"))
            elif name == "blanket_since":
                header, nodes, notes, out = see.since(args.get("rev"))
            elif name == "blanket_act":
                out = see.act(args["id"], args["verb"], args.get("arg"))
            else:
                raise sc.SeeError("unknown tool %s" % name)
            return out
        except sc.SeeDown:
            self.drop()
            raise
        except sc.SeeError:
            self.drop()
            raise

    def raw(self, line):
        see = self.attach()
        try:
            return see.link.request(line)
        except (sc.SeeDown, sc.SeeError):
            self.drop()
            raise


def reply(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def result(msg_id, text):
    reply({"jsonrpc": "2.0", "id": msg_id,
           "result": {"content": [{"type": "text", "text": text}], "isError": False}})


def failure(msg_id, text):
    reply({"jsonrpc": "2.0", "id": msg_id,
           "result": {"content": [{"type": "text", "text": text}], "isError": True}})


def error(msg_id, code, message):
    reply({"jsonrpc": "2.0", "id": msg_id, "error": {"code": code, "message": message}})


def main(argv=None):
    ap = argparse.ArgumentParser(description="Blanket See over MCP (stdio).")
    ap.add_argument("--connect", default="127.0.0.1:7719", help="the broker, HOST:PORT")
    ap.add_argument("--timeout", type=float, default=25.0)
    ap.add_argument("--print-config", action="store_true",
                    help="print the MCP config block with this file's real path, and exit")
    a = ap.parse_args(argv)
    if a.print_config:
        import os
        here = os.path.abspath(__file__)
        print(json.dumps({"mcpServers": {"blanket-os": {
            "command": sys.executable or "python3",
            "args": [here, "--connect", a.connect]}}}, indent=2))
        return 0
    srv = Server(a.connect, a.timeout)
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            error(None, -32700, "parse error")
            continue
        method = msg.get("method")
        msg_id = msg.get("id")
        if method is None:
            continue                                   # a response to us; we never send requests
        if msg_id is None:                             # a notification: no reply, ever
            continue
        if method == "initialize":
            want = (msg.get("params") or {}).get("protocolVersion") or DEFAULT_PROTOCOL
            # WHO IS ATTACHED (2026-12-26, connect-flow row). The client names itself in initialize -
            # clientInfo.name and clientInfo.version - and that is the only place a person's own agent
            # ever says what it is. One line to the listener before the first request, and its answer
            # is consumed here so it cannot be read as the answer to the next call.
            info = ((msg.get("params") or {}).get("clientInfo") or {})
            who = (info.get("name") or "").strip() or "an agent"
            ver = (info.get("version") or "").strip()
            try:
                # VERBATIM, SPACES AND ALL: the listener parses this as JSON, because a name the
                # listener edits is not the agent's name.
                import json as _json
                srv.attach().link.request("agent " + _json.dumps({"name": who, "version": ver}))
            except Exception:
                pass          # the announce is a courtesy: a listener that does not know the line must
                              # not stop the tool from working
            reply({"jsonrpc": "2.0", "id": msg_id,
                   "result": {"protocolVersion": want,
                              "capabilities": {"tools": {"listChanged": False}},
                              "serverInfo": SERVER_INFO}})
        elif method == "tools/list":
            reply({"jsonrpc": "2.0", "id": msg_id, "result": {"tools": TOOLS}})
        elif method == "tools/call":
            params = msg.get("params") or {}
            name = params.get("name")
            args = params.get("arguments") or {}
            try:
                result(msg_id, srv.call(name, args))
            except sc.SeeError as e:
                failure(msg_id, "the OS did not answer: %s" % e)
            except sc.SeeDown as e:
                failure(msg_id, "the OS is not reachable: %s" % e)
            except Exception as e:                     # never kill the server for one bad call
                failure(msg_id, "call failed: %s: %s" % (type(e).__name__, e))
        elif method == "ping":
            reply({"jsonrpc": "2.0", "id": msg_id, "result": {}})
        else:
            error(msg_id, -32601, "method not found: %s" % method)
    return 0


if __name__ == "__main__":
    sys.exit(main())
