#!/usr/bin/env python3
"""Start the Tavily server the way an assistant would and run one real search.

  live_probe.py [claude|codex|opencode] [--query Q] [--timeout S]
  live_probe.py --check-schema [--package SPEC] [--query Q] [--timeout S]

Without --check-schema: reads the server command from that assistant's
installed configuration (not from this checkout) and speaks MCP over stdio —
initialize, tools/list, one tools/call of `tavily_search` — exiting 0 only when
the search returned at least one URL. The key is read by the proxy from its
key file.

With --check-schema (what update.sh runs on a new version): first starts the
unfiltered server, `npx -y SPEC` (default: the pin in lib/wire.py), with the
key from the key file in its environment, and exits 1 when its `tavily_search`
lacks `max_results` or any property the proxy removes (lib/proxy.py DROPPED) —
the clamp would silently stop applying. Then it does the same search through
lib/proxy.py of this checkout and also fails when the proxy still offers a
property it should have removed.

Costs two Tavily credits (the proxy forces search_depth advanced); no test suite runs it. Standard library only; the
`codex` choice needs Python 3.11 (tomllib). The key is never printed.
"""
import argparse
import json
import os
import re
import signal
import subprocess
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "lib"))
import proxy  # noqa: E402
import wire  # noqa: E402

HOME = os.path.expanduser("~")
NAME = wire.NAME


def command_for(ide):
    if ide == "claude":
        e = json.load(open(os.path.join(HOME, ".claude.json")))["mcpServers"][NAME]
        return [e["command"]] + e.get("args", []), e.get("env", {})
    if ide == "opencode":
        e = json.load(open(os.path.join(HOME, ".config/opencode/opencode.json")))["mcp"][NAME]
        return e["command"], e.get("environment", {})
    import tomllib
    e = tomllib.load(open(os.path.join(HOME, ".codex/config.toml"), "rb"))["mcp_servers"][NAME]
    return [e["command"]] + e.get("args", []), e.get("env", {})


class Server:
    """One MCP server on stdio, spoken to line by line."""

    def __init__(self, argv, env, timeout):
        # A process group of its own: `npx` starts the server as a child that
        # holds the stdout pipe, so killing npx alone would leave this reader
        # waiting for an EOF that never comes. The timer and close() end the group.
        self.proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.DEVNULL, env={**os.environ, **env}, text=True,
                                     start_new_session=True)
        self.timer = threading.Timer(timeout, self.kill_group)
        self.timer.daemon = True
        self.timer.start()
        self.next_id = 0

    def kill_group(self):
        try:
            os.killpg(self.proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass

    def send(self, msg):
        self.proc.stdin.write(json.dumps(msg) + "\n")
        self.proc.stdin.flush()

    def call(self, method, params=None):
        self.next_id += 1
        rid = self.next_id
        msg = {"jsonrpc": "2.0", "id": rid, "method": method}
        if params is not None:
            msg["params"] = params
        self.send(msg)
        for line in self.proc.stdout:
            try:
                reply = json.loads(line)
            except ValueError:
                continue
            if reply.get("id") == rid:
                if "error" in reply:
                    raise SystemExit(f"error from server: {reply['error']}")
                return reply["result"]
        raise SystemExit("server exited or timed out before answering")

    def start(self):
        info = self.call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                        "clientInfo": {"name": "tavily-search-probe", "version": "1"}})
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        return info.get("serverInfo", {})

    def tools(self):
        out, cursor = [], None
        while True:
            result = self.call("tools/list", {"cursor": cursor} if cursor else None)
            out += result["tools"]
            cursor = result.get("nextCursor")
            if not cursor:
                return out

    def close(self):
        self.timer.cancel()
        self.kill_group()
        self.proc.wait()


def read_key():
    try:
        key = proxy.read_key()
    except (OSError, ValueError) as exc:
        raise SystemExit(f"cannot read {proxy.key_path()}: {exc.__class__.__name__}")
    if key is None:
        raise SystemExit(f"no API key: {proxy.key_path()} is missing or empty")
    return key


def raw_schema(package, timeout):
    """The tavily_search tool exactly as the unfiltered server lists it."""
    server = Server(["npx", "-y", package], {"TAVILY_API_KEY": read_key()}, timeout)
    try:
        info = server.start()
        print(f"unfiltered server: {info.get('name')} {info.get('version')} ({package})")
        tools = {t["name"]: t for t in server.tools()}
    finally:
        server.close()
    if proxy.TOOL not in tools:
        raise SystemExit(f"{proxy.TOOL} is not among the unfiltered server's tools: {', '.join(sorted(tools))}")
    return tools[proxy.TOOL].get("inputSchema", {}).get("properties", {})


def check_schema(package, timeout):
    props = raw_schema(package, timeout)
    missing = [n for n in (*proxy.DROPPED, "max_results") if n not in props]
    if missing:
        print(f"schema: {proxy.TOOL} no longer has {', '.join(missing)} — lib/proxy.py clamps names "
              f"this version does not use; read its tools/list before pinning it")
        return False
    print(f"schema: {proxy.TOOL} still has {', '.join((*proxy.DROPPED, 'max_results'))}")
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("ide", nargs="?", default="claude", choices=("claude", "codex", "opencode"))
    ap.add_argument("--check-schema", action="store_true")
    ap.add_argument("--package", default=f"{wire.PACKAGE}@{wire.VERSION}", help="with --check-schema")
    ap.add_argument("--query", default="terraform aws provider")
    ap.add_argument("--timeout", type=float, default=120)
    a = ap.parse_args()

    if a.check_schema:
        if not check_schema(a.package, a.timeout):
            return 1
        argv, env = [sys.executable, os.path.join(HERE, "..", "lib", "proxy.py"), "npx", "-y", a.package], {}
    else:
        argv, env = command_for(a.ide)
    print(f"server: {' '.join(argv)}")
    server = Server(argv, env, a.timeout)
    try:
        info = server.start()
        print(f"initialize: {info.get('name')} {info.get('version')}")
        tools = server.tools()
        names = sorted(t["name"] for t in tools)
        print(f"tools: {', '.join(names)}")
        if names != [proxy.TOOL]:
            print(f"expected exactly one tool, {proxy.TOOL}")
            return 1
        offered = tools[0].get("inputSchema", {}).get("properties", {})
        leaked = [n for n in proxy.DROPPED if n in offered]
        if leaked:
            print(f"the proxy still offers {', '.join(leaked)}")
            return 1
        cap = offered.get("max_results", {}).get("maximum")
        if cap != proxy.MAX_RESULTS:
            print(f"the proxy offers max_results with maximum {cap!r}, not {proxy.MAX_RESULTS}")
            return 1
        result = server.call("tools/call", {"name": proxy.TOOL, "arguments": {"query": a.query, "max_results": 3}})
        text = "".join(c.get("text", "") for c in result.get("content", []))
        urls = re.findall(r"https?://[^\s)\]]+", text)
        print(f"search {a.query!r}: {len(urls)} url(s)")
        for u in urls[:3]:
            print(f"  {u}")
        if not urls:
            print(text[:400])
            return 1
        return 0
    finally:
        server.close()


if __name__ == "__main__":
    sys.exit(main())
