#!/usr/bin/env python3
"""Register the Tavily MCP server with one assistant, or take it away.

  wire.py <claude|codex|opencode> [--no-rule] [--remove] [--dry-run] [--check]
  wire.py proxy                   print where the proxy is installed
  wire.py keyfile                 print where the API key is kept
  wire.py package                 print the pinned npm package

What each assistant gets. Files (the rule, the proxy) are copied by install.sh;
this script writes only the configuration:

  claude    ~/.claude.json            mcpServers.tavily — the user scope
                                      Claude Code reads by default
            ~/.claude/mcp.json        the same entry, only where this file
                                      exists (a setup launched with
                                      --mcp-config ~/.claude/mcp.json)
            ~/.claude/mcp-disabled.json
                                      updated instead of mcp.json when the
                                      server is parked there (mcp-tools)
  codex     ~/.codex/config.toml      [mcp_servers.tavily] with
                                      default_tools_approval_mode = "approve"
            ~/.codex/mcp-disabled.toml
                                      updated instead when parked there
            ~/.codex/AGENTS.md        an @-line naming the rule file
  opencode  ~/.config/opencode/opencode.json
                                      mcp.tavily with codemode: false, and the
                                      rule file in "instructions"; an
                                      "enabled": false set by hand or by
                                      mcp-tools is kept

The entry named tavily is ours: its command and arguments are rewritten to the
pinned form below, the keys of a remote server (url, headers, a type other than
stdio) are dropped, and so are env.TAVILY_API_KEY and env.DEFAULT_PARAMETERS:
the key lives in a file the proxy reads, never in an assistant's configuration,
and the proxy fixes the search parameters. Any other key of the entry, every
other variable of its env, and every other server and key keep their value. The
layout does not always survive: a JSON file is rewritten whole with two-space
indentation, and config.toml comes back with LF line endings.

config.toml is edited as text, because Python before 3.11 has no TOML parser.
Where tomllib exists, the file is parsed first and the result before it is
written: a file that does not parse, a tavily written as an inline table, or an
edit that would not parse are refused (exit 1, file untouched). A configuration
file is backed up before it is written, outside every directory an assistant
reads (~/.local/state/tavily-search/backups/). Those backups can still hold the
key of an entry that had it in env.

Exit codes: 0 done or already current, 3 the assistant is not set up (not an
error), 4 --check found something to change, 1 a file could not be read or
written.
"""
import argparse
import json
import os
import re
import shutil
import sys
import time

NAME = "tavily"
PACKAGE = "tavily-mcp"
# Pinned: a new upstream version arrives with a release of this repository, not
# on whatever day npx resolves it. proxy.py relies on the tool name and the
# argument names of this version.
VERSION = "0.2.22"

HOME = os.path.expanduser("~")
STATE = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.join(HOME, ".local", "state"), "tavily-search")
# The assistants start the server through lib/proxy.py, installed here: it
# filters the tools and clamps the arguments, and hands the key to the server
# (see its docstring). The path is absolute because no assistant expands ~ in a
# command.
SHARE = os.path.join(os.environ.get("XDG_DATA_HOME") or os.path.join(HOME, ".local", "share"), "tavily-search")
PROXY = os.path.join(SHARE, "proxy.py")
KEY_FILE = (os.environ.get("TAVILY_SEARCH_KEY_FILE")
            or os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.join(HOME, ".config"), "tavily-search", "key"))
COMMAND = ["python3", PROXY, "npx", "-y", f"{PACKAGE}@{VERSION}"]
BACKUPS = os.path.join(STATE, "backups")

CLAUDE_JSON = os.path.join(HOME, ".claude.json")
CLAUDE_DIR = os.path.join(HOME, ".claude")
CLAUDE_MCP = os.path.join(CLAUDE_DIR, "mcp.json")
CLAUDE_PARKED = os.path.join(CLAUDE_DIR, "mcp-disabled.json")
CODEX_DIR = os.path.join(HOME, ".codex")
CODEX_CONFIG = os.path.join(CODEX_DIR, "config.toml")
CODEX_PARKED = os.path.join(CODEX_DIR, "mcp-disabled.toml")
CODEX_AGENTS = os.path.join(CODEX_DIR, "AGENTS.md")
OPENCODE_DIR = os.path.join(HOME, ".config", "opencode")
OPENCODE_CONFIG = os.path.join(OPENCODE_DIR, "opencode.json")

RULE = "tavily-search.md"
CODEX_RULE = os.path.join(CODEX_DIR, "memories", RULE)
OPENCODE_ENTRY = f"~/.config/opencode/instructions/{RULE}"

# Variables of an entry's env that never stay: the key (the proxy reads it from
# KEY_FILE) and the search defaults (the proxy forces them).
DROPPED_ENV = ("TAVILY_API_KEY", "DEFAULT_PARAMETERS")


# ---------------------------------------------------------------- helpers

def backup(path):
    if not os.path.isfile(path):
        return
    os.makedirs(BACKUPS, mode=0o700, exist_ok=True)
    rel = path.replace(HOME, "").replace("\\", "/")
    tag = rel.strip("/").replace("/.", "/").lstrip(".").replace("/", "-")
    shutil.copy2(path, os.path.join(BACKUPS, f"{tag}.bak.{int(time.time())}"))


def atomic_write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.tavily-search-tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(text)
    if os.path.exists(path):
        shutil.copymode(path, tmp)
    os.replace(tmp, path)


class Unreadable(Exception):
    pass


def load_json(path):
    """dict, or None when the file is missing. Raises Unreadable otherwise."""
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except FileNotFoundError:
        return None
    except ValueError as exc:
        raise Unreadable(f"{path} is not plain JSON ({exc})")
    if not isinstance(data, dict):
        raise Unreadable(f"{path} is not a JSON object")
    return data


def dump_json(data):
    return json.dumps(data, indent=2, ensure_ascii=False) + "\n"


def read_text(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return fh.read()
    except FileNotFoundError:
        return None


class Plan:
    """Pending writes: path -> new text, plus the lines to report."""

    def __init__(self):
        self.writes = {}
        self.lines = []

    def put(self, path, old, new, what):
        """new None deletes the file."""
        if old == new:
            return
        self.writes[path] = new
        if what:
            self.lines.append(what)

    def apply(self):
        for path, text in self.writes.items():
            backup(path)
            if text is None:
                if os.path.exists(path):
                    os.remove(path)
            else:
                atomic_write(path, text)


# ---------------------------------------------------------------- entries

def strip_env(env):
    return {k: v for k, v in (env or {}).items() if k not in DROPPED_ENV}


# Keys of a remote server. An entry named tavily is ours, and this installer
# installs a local one: left in, they would keep the assistant on the URL.
REMOTE_KEYS = ("url", "headers")


def claude_entry(old):
    entry = {k: v for k, v in (old or {}).items() if k not in REMOTE_KEYS}
    if entry.get("type", "stdio") != "stdio":
        entry.pop("type")
    entry["command"] = COMMAND[0]
    entry["args"] = COMMAND[1:]
    env = strip_env(entry.get("env"))
    if env:
        entry["env"] = env
    else:
        entry.pop("env", None)
    return entry


def opencode_entry(old):
    entry = {k: v for k, v in (old or {}).items() if k not in REMOTE_KEYS}
    entry["type"] = "local"
    entry["command"] = list(COMMAND)
    # Opencode's Code Mode hides MCP tools behind `execute`; with it off they are
    # ordinary tools named tavily_tavily_search, which is what the rule tells the
    # model to call.
    entry["codemode"] = False
    env = strip_env(entry.get("environment"))
    if env:
        entry["environment"] = env
    else:
        entry.pop("environment", None)
    return entry


# ---------------------------------------------------------------- claude

def wire_claude(remove, plan):
    if not os.path.isdir(CLAUDE_DIR) and not os.path.exists(CLAUDE_JSON):
        return 3
    parked = load_json(CLAUDE_PARKED) or {}
    is_parked = NAME in parked.get("mcpServers", {})

    # mcp.json / mcp-disabled.json: only on a machine that uses them.
    for path in (CLAUDE_MCP, CLAUDE_PARKED):
        data = load_json(path)
        if data is None:
            continue
        servers = data.get("mcpServers", {})
        if remove:
            if NAME not in servers:
                continue
            servers.pop(NAME)
            plan.put(path, None, dump_json(data), f"server removed from {tilde(path)}")
            continue
        if path == CLAUDE_MCP and is_parked:
            continue            # parked: the copy in mcp-disabled.json is the one to update
        if path == CLAUDE_PARKED and not is_parked:
            continue
        old = servers.get(NAME)
        new = claude_entry(old)
        if old != new:
            data.setdefault("mcpServers", {})[NAME] = new
            plan.put(path, None, dump_json(data),
                     f"server {'updated' if old else 'added'} in {tilde(path)}")

    # ~/.claude.json: the user scope. Left alone while parked, as mcp-tools does.
    data = load_json(CLAUDE_JSON)
    servers = (data or {}).get("mcpServers", {})
    if remove:
        if NAME in servers:
            servers.pop(NAME)
            plan.put(CLAUDE_JSON, None, dump_json(data), f"server removed from {tilde(CLAUDE_JSON)}")
        return 0
    if is_parked:
        plan.lines.append(f"parked in {tilde(CLAUDE_PARKED)} — {tilde(CLAUDE_JSON)} left alone")
        return 0
    old = servers.get(NAME)
    new = claude_entry(old)
    if old != new:
        data = data if data is not None else {}
        data.setdefault("mcpServers", {})[NAME] = new
        plan.put(CLAUDE_JSON, None, dump_json(data),
                 f"server {'updated' if old else 'added'} in {tilde(CLAUDE_JSON)}")
    return 0


# ---------------------------------------------------------------- opencode

def wire_opencode(with_rule, remove, plan):
    if not os.path.isdir(OPENCODE_DIR):
        return 3
    if not os.path.exists(OPENCODE_CONFIG) and os.path.exists(OPENCODE_CONFIG + "c"):
        raise Unreadable(f"{OPENCODE_CONFIG}c is JSONC — add the entry by hand "
                         f"(see `wire.py opencode --dry-run` on a plain JSON copy)")
    data = load_json(OPENCODE_CONFIG)
    if data is None:
        if remove:
            return 0
        data = {"$schema": "https://opencode.ai/config.json"}
    before = dump_json(data)
    mcp = data.get("mcp", {})
    arr = data.get("instructions", [])
    if remove:
        mcp.pop(NAME, None)
        if not mcp:
            data.pop("mcp", None)
        if OPENCODE_ENTRY in arr:
            arr.remove(OPENCODE_ENTRY)
            if not arr:
                data.pop("instructions", None)
        plan.put(OPENCODE_CONFIG, before, dump_json(data), f"server and rule removed from {tilde(OPENCODE_CONFIG)}")
        return 0
    old = mcp.get(NAME)
    new = opencode_entry(old)
    what = []
    if old != new:
        data.setdefault("mcp", {})[NAME] = new
        what.append(f"server {'updated' if old else 'added'}")
    if with_rule and OPENCODE_ENTRY not in arr:
        data.setdefault("instructions", []).append(OPENCODE_ENTRY)
        what.append("rule listed in instructions")
    if new.get("enabled") is False:
        plan.lines.append(f"parked (\"enabled\": false) in {tilde(OPENCODE_CONFIG)} — kept")
    plan.put(OPENCODE_CONFIG, before, dump_json(data), f"{', '.join(what)} in {tilde(OPENCODE_CONFIG)}")
    return 0


# ---------------------------------------------------------------- codex

try:
    import tomllib          # Python 3.11+. Older: the patterns below are all there is.
except ImportError:         # pragma: no cover — exercised on 3.8–3.10 only
    tomllib = None


def toml_str(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def toml_key(k):
    return k if re.fullmatch(r"[A-Za-z0-9_\-]+", k) else toml_str(k)


def toml_value(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return str(v)
    if isinstance(v, str):
        return toml_str(v)
    raise Unreadable(f"cannot carry over the env value {v!r}")


# The server's table header in any spelling TOML allows on one line: bare or
# quoted name, spaces around the dots and brackets, a trailing comment.
_NAME = r"""(?:tavily|"tavily"|'tavily')"""
HEADER_RE = re.compile(r"^\s*\[\s*mcp_servers\s*\.\s*" + _NAME + r"\s*\]\s*(?:#.*)?$")
SUB_RE = re.compile(r"^\s*\[\s*mcp_servers\s*\.\s*" + _NAME + r"\s*\.\s*([^\]]+?)\s*\]\s*(?:#.*)?$")
# A key, bare or quoted.
KEY_RE = re.compile(r"""^\s*(?:"([^"]*)"|'([^']*)'|([A-Za-z0-9_\-]+))\s*=""")
# `env.TAVILY_API_KEY = "…"` inside the main table: a dotted key, which KEY_RE
# does not see as a key.
DOTTED_ENV_RE = re.compile(r"""^\s*env\s*\.\s*(?:"([^"]*)"|'([^']*)'|([A-Za-z0-9_\-]+))\s*=""")


def key_of(line):
    m = KEY_RE.match(line)
    return next(g for g in m.groups() if g is not None) if m else None


def is_table(line):
    return line.lstrip().startswith("[") and key_of(line) is None


def section_range(lines):
    """(start, end) of [mcp_servers.tavily] and its sub-tables, or (None, None)."""
    start = next((i for i, ln in enumerate(lines) if HEADER_RE.match(ln)), None)
    if start is None:
        return None, None
    end = len(lines)
    for i in range(start + 1, len(lines)):
        if is_table(lines[i]) and not SUB_RE.match(lines[i]):
            end = i
            break
    while end > start + 1 and not lines[end - 1].strip():
        end -= 1
    return start, end


def parse_toml(text, path):
    """The parsed file, or None where tomllib is missing. A file that does not
    parse is left alone, as a broken opencode.json is."""
    if tomllib is None:
        return None
    try:
        return tomllib.loads(text)
    except tomllib.TOMLDecodeError as exc:
        raise Unreadable(f"{path} is not valid TOML ({exc})")


def inline_env(value, path):
    """The variables of `env = { … }` as a dict."""
    value = value.strip()
    if tomllib is not None:
        try:
            env = tomllib.loads("v = " + value)["v"]
        except tomllib.TOMLDecodeError as exc:
            raise Unreadable(f"{path}: cannot read env of {NAME} ({exc})")
        if not isinstance(env, dict):
            raise Unreadable(f"{path}: env of {NAME} is not a table")
        return env
    m = re.fullmatch(r"\{(.*)\}\s*(?:#.*)?", value)
    pair = r"""\s*([A-Za-z0-9_\-]+)\s*=\s*"((?:[^"\\]|\\.)*)"\s*"""
    if not m or not re.fullmatch(f"(?:{pair},)*(?:{pair})?", m.group(1)):
        raise Unreadable(f"{path}: cannot read env of {NAME} without Python 3.11 — "
                         f"move it to an [mcp_servers.{NAME}.env] table")
    return dict(re.findall(pair, m.group(1)))


def codex_section(old_lines, path):
    """Our section. Kept from the old one: every key of the main table except
    command, args, env and the approval mode; every variable of env — inline
    table, dotted keys or sub-table — except the ones in DROPPED_ENV; every
    other sub-table, verbatim. A multi-line array value of a dropped key is
    dropped whole."""
    extra, env_lines, subs = [], [], []
    where, skipping = "main", False
    for ln in old_lines[1:]:
        s = ln.strip()
        if skipping:
            skipping = "]" not in s
            continue
        if is_table(ln):
            m = SUB_RE.match(ln)
            where = "env" if m and m.group(1).strip("\"'") == "env" else "sub"
            if where == "sub":
                subs.append(ln)
            continue
        key = key_of(ln)
        if where == "main":
            if key == "default_tools_approval_mode":
                continue
            m = DOTTED_ENV_RE.match(ln)
            if m and next(g for g in m.groups() if g is not None) in DROPPED_ENV:
                continue
            if key in ("command", "args", "env"):
                value = ln.split("=", 1)[1].strip()
                if key == "env":
                    for k, v in inline_env(value, path).items():
                        if k not in DROPPED_ENV:
                            env_lines.append(f"{toml_key(k)} = {toml_value(v)}")
                skipping = value.startswith("[") and "]" not in value
                continue
            if s:
                extra.append(ln)
        elif where == "env":
            if key in DROPPED_ENV:
                continue
            if s:
                env_lines.append(ln)
        else:
            subs.append(ln)
    # Without it Codex asks before every search. The one tool the proxy leaves,
    # tavily_search, only reads.
    out = [f"[mcp_servers.{NAME}]",
           f"command = {toml_str(COMMAND[0])}",
           "args = [" + ", ".join(toml_str(a) for a in COMMAND[1:]) + "]",
           'default_tools_approval_mode = "approve"'] + extra
    if env_lines:
        out += ["", f"[mcp_servers.{NAME}.env]"] + env_lines
    if subs:
        out += [""] + subs
    return out


TOP_DOTTED_RE = re.compile(r"^\s*mcp_servers\s*\.\s*" + _NAME + r"\s*[.=]")
IN_TABLE_RE = re.compile(r"^\s*" + _NAME + r"\s*[.=]")


def inline_defined(lines):
    """The server written as a key rather than as its own table:
    `mcp_servers.tavily = {…}` at the top level, or `tavily = {…}` /
    `tavily.command = …` inside [mcp_servers]. Found without a parser, so
    it works on Python 3.8–3.10 too."""
    table = ""
    for ln in lines:
        if is_table(ln):
            table = re.sub(r"[\s\"']", "", ln.split("]")[0].lstrip(" \t["))
            continue
        if (table == "" and TOP_DOTTED_RE.match(ln)) or (table == "mcp_servers" and IN_TABLE_RE.match(ln)):
            return True
    return False


def codex_lists(path):
    """True when the file defines the server, in any form."""
    text = read_text(path)
    if text is None:
        return False
    lines = text.splitlines()
    if section_range(lines)[0] is not None or inline_defined(lines):
        return True
    data = parse_toml(text, path)
    return data is not None and NAME in data.get("mcp_servers", {})


def codex_put(path, remove, plan, create):
    text = read_text(path)
    if text is None and not create:
        return False
    data = parse_toml(text or "", path)
    lines = (text or "").splitlines()
    start, end = section_range(lines)
    if start is None and (inline_defined(lines)
                          or (data is not None and NAME in data.get("mcp_servers", {}))):
        raise Unreadable(f"{path} defines {NAME} inline (`{NAME} = {{ … }}` or a dotted key); "
                         f"the installer edits only a [mcp_servers.{NAME}] table — rewrite it as "
                         f"one, or remove it, and run again")
    if remove:
        if start is None:
            return False
        before, after = lines[:start], lines[end:]
        while before and not before[-1].strip():
            before.pop()
        while after and not after[0].strip():
            after.pop(0)
        body = before + ([""] if before and after else []) + after
        new = "\n".join(body) + ("\n" if body else "")
        what = f"server removed from {tilde(path)}"
    elif start is None:
        if not create:
            return False
        section = codex_section([f"[mcp_servers.{NAME}]"], path)
        body = lines + ([""] if lines and lines[-1].strip() else []) + section
        new = "\n".join(body) + "\n"
        what = f"server added in {tilde(path)}"
    else:
        section = codex_section(lines[start:end], path)
        new = "\n".join(lines[:start] + section + lines[end:]) + "\n"
        what = f"server updated in {tilde(path)}"
    check_codex(new, path, remove)
    plan.put(path, text, new, what)
    return True


def check_codex(text, path, remove):
    """Refuse to write a file Codex could not load. Without tomllib there is no
    parser to ask, and the patterns above are the only protection."""
    if tomllib is None:
        return
    try:
        servers = tomllib.loads(text).get("mcp_servers", {})
    except tomllib.TOMLDecodeError as exc:
        raise Unreadable(f"{path}: the edit would leave invalid TOML ({exc}) — "
                         f"file left as it was; please report this")
    if remove == (NAME in servers) or (not remove and (
            servers[NAME].get("args") != COMMAND[1:]
            or any(k in servers[NAME].get("env", {}) for k in DROPPED_ENV))):
        raise Unreadable(f"{path}: the edit did not come out as intended — file left as it was")


def wire_codex(with_rule, remove, plan):
    if not os.path.isdir(CODEX_DIR):
        return 3
    if remove:
        codex_put(CODEX_CONFIG, True, plan, False)
        codex_put(CODEX_PARKED, True, plan, False)
    elif codex_lists(CODEX_PARKED):
        codex_put(CODEX_PARKED, False, plan, False)
        plan.lines.append(f"parked in {tilde(CODEX_PARKED)} — {tilde(CODEX_CONFIG)} left alone")
    else:
        codex_put(CODEX_CONFIG, False, plan, True)
    wire_codex_agents(with_rule, remove, plan)
    return 0


def wire_codex_agents(with_rule, remove, plan):
    """Matched by file name: an @-line naming the rule from elsewhere counts."""
    body = read_text(CODEX_AGENTS) or ""
    lines = body.splitlines()
    ours = [ln for ln in lines if ln.startswith("@") and ln.rstrip().rsplit("/", 1)[-1] == RULE]
    if remove:
        if ours:
            keep = [ln for ln in lines if ln not in ours]
            plan.put(CODEX_AGENTS, body, "\n".join(keep) + ("\n" if keep else ""),
                     "rule reference removed from AGENTS.md")
        return
    if not with_rule or ours:
        return
    sep = "\n" if body and not body.endswith("\n") else ""
    plan.put(CODEX_AGENTS, body, body + sep + f"@{CODEX_RULE}\n", "rule referenced from AGENTS.md")


# ---------------------------------------------------------------- main

def tilde(path):
    return "~" + path[len(HOME):] if path.startswith(HOME) else path


def main(argv):
    if argv[:1] == ["proxy"]:
        print(PROXY)
        return 0
    if argv[:1] == ["keyfile"]:
        print(KEY_FILE)
        return 0
    if argv[:1] == ["package"]:
        print(f"{PACKAGE}@{VERSION}")
        return 0
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("ide", choices=("claude", "codex", "opencode"))
    ap.add_argument("--no-rule", action="store_true")
    ap.add_argument("--remove", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--check", action="store_true", help="exit 4 when something would change")
    a = ap.parse_args(argv)

    plan = Plan()
    try:
        if a.ide == "claude":
            rc = wire_claude(a.remove, plan)
        elif a.ide == "opencode":
            rc = wire_opencode(not a.no_rule, a.remove, plan)
        else:
            rc = wire_codex(not a.no_rule, a.remove, plan)
    except Unreadable as exc:
        print(f"    {exc} — left untouched", file=sys.stderr)
        return 1
    if rc == 3:
        print(f"    {a.ide} not set up here — skipped")
        return 3

    dry = a.dry_run or a.check
    if not dry:
        try:
            plan.apply()
        except OSError as exc:
            print(f"    {exc}", file=sys.stderr)
            return 1
    prefix = "    would: " if dry else "    "
    for line in plan.lines:
        print(prefix + line if not line.startswith("parked") else "    " + line)
    if not plan.writes:
        print("    = already current")
    return 4 if a.check and plan.writes else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
