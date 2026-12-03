#!/usr/bin/env python3
"""Register the Tavily MCP server with one assistant, or take it away.

  wire.py <claude|codex|opencode> [--no-rule] [--remove] [--dry-run] [--check]
  wire.py proxy                   print where the proxy is installed
  wire.py keyfile                 print where the API key is kept
  wire.py key [--dry-run] [--entries-only]
                                  create the key file from TAVILY_API_KEY, or from
                                  the key an existing tavily entry holds;
                                  --entries-only leaves TAVILY_API_KEY out
  wire.py key-status              present 0600 | present <mode> | missing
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

`key` has its own: 0 the key file was written, 3 it already holds a key (left
alone), 2 no key anywhere (the caller asks for one) or a key it will not use (a
link, blanks inside, not UTF-8, another key in an entry: the reason is on
stderr and nothing is written), 1 it could not be written. It looks in the key
file first, then in TAVILY_API_KEY, then in the env of every tavily entry, active
or parked, in every file named above; a value written as a reference (`${NAME}`)
is not a key and is skipped. It prints the source, never the key. It runs before
the entries are rewritten or removed, which is what takes the key out of them
(uninstall.sh runs it with --entries-only). `key-status` exits 0 only for
`present 0600`.
"""
import argparse
import errno
import json
import os
import re
import shutil
import stat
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
DEFAULT_KEY_FILE = os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.join(HOME, ".config"), "tavily-search", "key")
KEY_FILE_VAR = "TAVILY_SEARCH_KEY_FILE"
# Set when the installer runs: the proxy reads it at every start, and an assistant
# does not inherit this shell, so each entry carries the path (see own_env).
KEY_FILE_SET = os.path.abspath(os.environ[KEY_FILE_VAR]) if os.environ.get(KEY_FILE_VAR) else None
KEY_FILE = KEY_FILE_SET or DEFAULT_KEY_FILE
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
# Ours as well, but rewritten rather than dropped: the path of the key file, set
# when TAVILY_SEARCH_KEY_FILE is set at install, gone when it is not.
MANAGED_ENV = DROPPED_ENV + (KEY_FILE_VAR,)


# ---------------------------------------------------------------- helpers

def backup(path):
    if not os.path.isfile(path):
        return
    os.makedirs(BACKUPS, mode=0o700, exist_ok=True)
    rel = path.replace(HOME, "").replace("\\", "/")
    tag = rel.strip("/").replace("/.", "/").lstrip(".").replace("/", "-")
    # Two backups of one file in one second must not overwrite each other: a
    # backup can be the only copy of a key.
    dest = os.path.join(BACKUPS, f"{tag}.bak.{int(time.time())}")
    n = 0
    while os.path.lexists(dest + (f".{n}" if n else "")):
        n += 1
    shutil.copy2(path, dest + (f".{n}" if n else ""))


def atomic_write(path, text):
    # A symlinked config stays a link: the file it points to is what changes.
    path = os.path.realpath(path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.tavily-search-tmp.{os.getpid()}"
    # Owner-only until the real mode is set: the file may hold other servers'
    # tokens, and must not exist for a moment as a 0644 copy.
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            if os.path.exists(path):
                shutil.copymode(path, tmp)
            else:
                umask = os.umask(0)
                os.umask(umask)
                os.chmod(tmp, 0o666 & ~umask)
            fh.write(text)
    except BaseException:
        os.remove(tmp)
        raise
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


def own_env(env):
    """The env of an entry we write: the variables that never stay dropped, the
    key file's path as the installer was run with it (a path, not a secret)."""
    out = {k: v for k, v in (env or {}).items() if k not in MANAGED_ENV}
    if KEY_FILE_SET:
        out[KEY_FILE_VAR] = KEY_FILE_SET
    return out


# Keys of a remote server. An entry named tavily is ours, and this installer
# installs a local one: left in, they would keep the assistant on the URL.
REMOTE_KEYS = ("url", "headers")


def claude_clean(old, clean=strip_env):
    """The entry as it is, minus the variables that never stay. For a copy that
    is parked: its command is not ours to touch, its key is not ours to keep."""
    entry = dict(old)
    env = clean(entry.get("env"))
    if env:
        entry["env"] = env
    else:
        entry.pop("env", None)
    return entry


def claude_entry(old):
    entry = {k: v for k, v in (old or {}).items() if k not in REMOTE_KEYS}
    if entry.get("type", "stdio") != "stdio":
        entry.pop("type")
    entry["command"] = COMMAND[0]
    entry["args"] = COMMAND[1:]
    return claude_clean(entry, own_env)


def opencode_entry(old):
    entry = {k: v for k, v in (old or {}).items() if k not in REMOTE_KEYS}
    entry["type"] = "local"
    entry["command"] = list(COMMAND)
    # Opencode's Code Mode hides MCP tools behind `execute`; with it off they are
    # ordinary tools named tavily_tavily_search, which is what the rule tells the
    # model to call.
    entry["codemode"] = False
    env = own_env(entry.get("environment"))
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
        if path == CLAUDE_PARKED and not is_parked:
            continue
        old = servers.get(NAME)
        if path == CLAUDE_MCP and is_parked:
            # Parked: the copy in mcp-disabled.json is the one to update. An entry
            # here is only cleaned of the key, never added or re-pointed.
            if old is None:
                continue
            new = claude_clean(old)
        else:
            new = claude_entry(old)
        if old != new:
            data.setdefault("mcpServers", {})[NAME] = new
            plan.put(path, None, dump_json(data),
                     f"server {'updated' if old else 'added'} in {tilde(path)}")

    # ~/.claude.json: the user scope. While parked its command is left alone, as
    # mcp-tools does; the key is not.
    data = load_json(CLAUDE_JSON)
    servers = (data or {}).get("mcpServers", {})
    if remove:
        if NAME in servers:
            servers.pop(NAME)
            plan.put(CLAUDE_JSON, None, dump_json(data), f"server removed from {tilde(CLAUDE_JSON)}")
        return 0
    old = servers.get(NAME)
    if is_parked:
        plan.lines.append(f"parked in {tilde(CLAUDE_PARKED)} — command in {tilde(CLAUDE_JSON)} left alone")
        if old is None:
            return 0
        new = claude_clean(old)
        if old != new:
            data["mcpServers"][NAME] = new
            plan.put(CLAUDE_JSON, None, dump_json(data), f"key removed from the entry in {tilde(CLAUDE_JSON)}")
        return 0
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
        if NAME not in mcp and OPENCODE_ENTRY not in arr:
            return 0            # nothing of ours: the file stays byte for byte
        if mcp.pop(NAME, None) is not None and not mcp:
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
    out = s.replace("\\", "\\\\").replace('"', '\\"')
    return '"' + out.replace("\n", "\\n").replace("\t", "\\t") + '"'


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


_ESCAPES = {'"': '"', "\\": "\\", "n": "\n", "t": "\t"}


def unescape(raw, path):
    """The value of a basic TOML string as read by pattern: toml_str escapes it
    again on the way out, so a raw copy would change on every migration."""
    def one(m):
        if m.group(1) not in _ESCAPES:
            raise Unreadable(f"{path}: cannot read env of {NAME} without Python 3.11 — "
                             f"it holds the escape \\{m.group(1)}")
        return _ESCAPES[m.group(1)]
    return re.sub(r"\\(.)", one, raw)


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
    return {k: unescape(v, path) for k, v in re.findall(pair, m.group(1))}


def codex_section(old_lines, path):
    """Our section. Kept from the old one: every key of the main table except
    command, args, env and the approval mode; every variable of env — inline
    table, dotted keys or sub-table — except the ones in MANAGED_ENV, and the
    key file's path when TAVILY_SEARCH_KEY_FILE is set; every other sub-table,
    verbatim. A multi-line array value of a dropped key is dropped whole."""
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
            if m:
                # `env.NAME = value` moves into the env table, which may come
                # back: a dotted key and a table of the same name do not mix.
                name = next(g for g in m.groups() if g is not None)
                if name not in MANAGED_ENV:
                    env_lines.append(f"{toml_key(name)} = {ln.split('=', 1)[1].strip()}")
                continue
            if key in ("command", "args", "env"):
                value = ln.split("=", 1)[1].strip()
                if key == "env":
                    for k, v in inline_env(value, path).items():
                        if k not in MANAGED_ENV:
                            env_lines.append(f"{toml_key(k)} = {toml_value(v)}")
                skipping = value.startswith("[") and "]" not in value
                continue
            if s:
                extra.append(ln)
        elif where == "env":
            if key in MANAGED_ENV:
                continue
            if s:
                env_lines.append(ln)
        else:
            subs.append(ln)
    if KEY_FILE_SET:
        env_lines.append(f"{KEY_FILE_VAR} = {toml_str(KEY_FILE_SET)}")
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


def codex_strip(old_lines, path):
    """The section as it is, minus the variables of DROPPED_ENV. For a copy that
    is parked: its command is not ours to touch, its key is not ours to keep."""
    out, where = [], "main"
    for ln in old_lines:
        if is_table(ln):
            m = SUB_RE.match(ln)
            where = "env" if m and m.group(1).strip("\"'") == "env" else ("sub" if m else "main")
            out.append(ln)
            continue
        key = key_of(ln)
        if where == "main":
            m = DOTTED_ENV_RE.match(ln)
            if m and next(g for g in m.groups() if g is not None) in DROPPED_ENV:
                continue
            if key == "env":
                env = inline_env(ln.split("=", 1)[1], path)
                kept = {k: v for k, v in env.items() if k not in DROPPED_ENV}
                if len(kept) != len(env):
                    if kept:
                        out.append("env = { " + ", ".join(f"{toml_key(k)} = {toml_value(v)}"
                                                          for k, v in kept.items()) + " }")
                    continue
        elif where == "env" and key in DROPPED_ENV:
            continue
        out.append(ln)
    # An env table left with nothing in it goes too.
    res, i = [], 0
    while i < len(out):
        m = SUB_RE.match(out[i])
        if m and m.group(1).strip("\"'") == "env":
            j = i + 1
            while j < len(out) and not is_table(out[j]):
                j += 1
            if not any(x.strip() for x in out[i + 1:j]):
                while res and not res[-1].strip():
                    res.pop()
                i = j
                continue
        res.append(out[i])
        i += 1
    return res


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


def codex_put(path, remove, plan, create, strip_only=False):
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
    elif strip_only:
        section = codex_strip(lines[start:end], path)
        new = "\n".join(lines[:start] + section + lines[end:]) + "\n"
        what = f"key removed from the entry in {tilde(path)}"
    else:
        section = codex_section(lines[start:end], path)
        new = "\n".join(lines[:start] + section + lines[end:]) + "\n"
        what = f"server updated in {tilde(path)}"
    check_codex(new, path, remove, strip_only)
    plan.put(path, text, new, what)
    return True


def check_codex(text, path, remove, strip_only=False):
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
            any(k in servers[NAME].get("env", {}) for k in DROPPED_ENV)
            or (not strip_only and (
                servers[NAME].get("args") != COMMAND[1:]
                or servers[NAME].get("env", {}).get(KEY_FILE_VAR) != KEY_FILE_SET
                or servers[NAME].get("default_tools_approval_mode") != "approve")))):
        raise Unreadable(f"{path}: the edit did not come out as intended — file left as it was")


def wire_codex(with_rule, remove, plan):
    if not os.path.isdir(CODEX_DIR):
        return 3
    if remove:
        codex_put(CODEX_CONFIG, True, plan, False)
        codex_put(CODEX_PARKED, True, plan, False)
    elif codex_lists(CODEX_PARKED):
        codex_put(CODEX_PARKED, False, plan, False)
        # The active file keeps its command, as mcp-tools leaves it; the key goes.
        codex_put(CODEX_CONFIG, False, plan, False, strip_only=True)
        plan.lines.append(f"parked in {tilde(CODEX_PARKED)} — command in {tilde(CODEX_CONFIG)} left alone")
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


# ---------------------------------------------------------------- the key file

KEY_VAR = "TAVILY_API_KEY"
# `${NAME}` (Claude Code, Codex) and `{env:NAME}` (Opencode) name a variable; they
# are not the key.
REFERENCE_RE = re.compile(r"\$\{[^}]*\}|\{env:[^}]*\}")


def usable(value):
    """The key as a string, or None for anything that is not one: missing, empty,
    not a string, a reference to a variable."""
    if not isinstance(value, str):
        return None
    value = value.strip()
    if not value or REFERENCE_RE.fullmatch(value):
        return None
    return value


def dig(data, *path):
    for step in path:
        data = data.get(step) if isinstance(data, dict) else None
    return data


def toml_value_str(raw, path):
    """The string on the right of `=` in a TOML line, or None."""
    raw = raw.strip()
    m = re.fullmatch(r'"((?:[^"\\]|\\.)*)"\s*(?:#.*)?', raw)
    if m:
        return unescape(m.group(1), path)
    m = re.fullmatch(r"'([^']*)'\s*(?:#.*)?", raw)
    return m.group(1) if m else None


def codex_entry_key(path):
    """The raw env.TAVILY_API_KEY of [mcp_servers.tavily] in a TOML file — table,
    dotted keys or inline — read by pattern so that it works without tomllib."""
    text = read_text(path)
    if text is None:
        return None
    lines = text.splitlines()
    start, end = section_range(lines)
    if start is None:
        return None
    where = "main"
    for ln in lines[start + 1:end]:
        if is_table(ln):
            m = SUB_RE.match(ln)
            where = "env" if m and m.group(1).strip("\"'") == "env" else "sub"
            continue
        key = key_of(ln)
        if where == "main":
            m = DOTTED_ENV_RE.match(ln)
            if m and next(g for g in m.groups() if g is not None) == KEY_VAR:
                return toml_value_str(ln.split("=", 1)[1], path)
            if key == "env":
                value = inline_env(ln.split("=", 1)[1], path).get(KEY_VAR)
                if value is not None:
                    return value
        elif where == "env" and key == KEY_VAR:
            return toml_value_str(ln.split("=", 1)[1], path)
    return None


def entry_key_sources():
    """(file, reader) for every file that can hold a tavily entry."""
    for path in (CLAUDE_JSON, CLAUDE_MCP, CLAUDE_PARKED):
        yield path, lambda p=path: dig(load_json(p), "mcpServers", NAME, "env", KEY_VAR)
    yield OPENCODE_CONFIG, lambda: dig(load_json(OPENCODE_CONFIG), "mcp", NAME, "environment", KEY_VAR)
    for path in (CODEX_CONFIG, CODEX_PARKED):
        yield path, lambda p=path: codex_entry_key(p)


class Refused(Exception):
    """The key file or the key cannot be used; the message holds no key."""


NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
# A hand-made key file is a line, not a book.
KEY_FILE_MAX = 65536


def has_blank(value):
    """True when the key holds whitespace or a control character: a newline in it
    would make a two-line file, and neither the proxy nor an API accepts it."""
    return any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in value)


def not_a_link(path):
    try:
        mode = os.lstat(path).st_mode
    except FileNotFoundError:
        return
    if stat.S_ISLNK(mode):
        raise Refused(f"{tilde(path)} is a symlink; not used")


def open_nofollow(path, flags):
    """os.open that never follows a link in the last component."""
    try:
        return os.open(path, flags | NOFOLLOW)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise Refused(f"{tilde(path)} is a symlink; not used")
        raise


def read_key_file():
    """The key file's text, stripped at both ends ('' when empty), or None when
    there is no file."""
    try:
        fd = open_nofollow(KEY_FILE, os.O_RDONLY)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as fh:
        if not stat.S_ISREG(os.fstat(fh.fileno()).st_mode):
            raise Refused(f"{tilde(KEY_FILE)} is not a regular file; not used")
        try:
            return fh.read(KEY_FILE_MAX).decode("utf-8").strip()
        except UnicodeDecodeError:      # the proxy reads it as UTF-8 and would stop with exit 2
            raise Refused(f"{tilde(KEY_FILE)} is not valid UTF-8; not used")


def entry_keys():
    """[(file, key)] for every tavily entry that holds a key of its own."""
    found = []
    for path, read in entry_key_sources():
        try:
            value = usable(read())
        except (Unreadable, OSError, ValueError) as exc:
            print(f"    {exc} — not searched for the key", file=sys.stderr)
            continue
        if value:
            found.append((path, value))
    return found


def other_keys(entries, key):
    return [path for path, value in entries if value != key]


def tighten(path, want, kind, dry_run):
    """Close a mode that lets the group or others in: the owner's own file or
    directory only, through a descriptor so that a link swapped in on the way
    is not followed. Returns the line to print, or None."""
    flags = os.O_RDONLY | (os.O_DIRECTORY if kind == "directory" else 0)
    try:
        fd = open_nofollow(path, flags)
    except FileNotFoundError:
        return None
    try:
        mode = os.fstat(fd).st_mode & 0o777
        if not mode & 0o077:
            return None
        if os.fstat(fd).st_uid != os.geteuid():
            raise Refused(f"{tilde(path)} has mode {mode:o} and is not yours: not used")
        line = f"key {kind} mode was {mode:o}, set to {want:o}"
        if dry_run:
            return f"would: {line}"
        os.fchmod(fd, want)
        return line
    finally:
        os.close(fd)


def write_key(value):
    """The key file, owner-only from the first byte: created 0600 (never written
    and then chmod-ed), in a directory created 0700, and on disk (file and
    directory fsynced) before anything else is rewritten. A link is never
    followed."""
    directory = os.path.dirname(KEY_FILE)
    if not os.path.isdir(directory):
        os.makedirs(directory, mode=0o700, exist_ok=True)
        os.chmod(directory, 0o700)
    try:
        fd = os.open(KEY_FILE, os.O_WRONLY | os.O_CREAT | os.O_EXCL | NOFOLLOW, 0o600)
    except FileExistsError:
        # An empty file left behind: it may be 0644, so the mode is fixed before
        # a byte goes in.
        fd = open_nofollow(KEY_FILE, os.O_WRONLY)
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size:
            os.close(fd)
            raise Refused(f"{tilde(KEY_FILE)} is not an empty regular file; not used")
        os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(value + "\n")
        fh.flush()
        os.fsync(fh.fileno())
    dfd = open_nofollow(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def settle(dry_run, entries_only=False):
    """The checks and the fixes that come before the key is used or written.
    Returns (key file text, key, source, lines): key is the one that will be
    used. entries_only: TAVILY_API_KEY is not a source (uninstall: it is not
    ours to copy into a file)."""
    not_a_link(KEY_FILE)
    directory = os.path.dirname(KEY_FILE)
    not_a_link(directory)
    text = read_key_file()
    if text and has_blank(text):
        raise Refused(f"{tilde(KEY_FILE)} holds a key with whitespace inside; not used")
    entries = entry_keys()
    if text:
        key, source = text, tilde(KEY_FILE)
    else:
        key, source = (None if entries_only else usable(os.environ.get(KEY_VAR))), KEY_VAR
        if not key and entries:
            key, source = entries[0][1], tilde(entries[0][0])
        if key and has_blank(key):
            raise Refused(f"the key from {source} has whitespace inside; not used")
    # A key in an entry that is not the one to be used would be taken out of the
    # entry and live on only in a backup: stop before anything is written.
    if key:
        clash = other_keys(entries, key)
        if clash:
            raise Refused("\n".join(f"{tilde(path)}: a different Tavily key" for path in clash) +
                          f"\nput the right key in {tilde(KEY_FILE)}, or remove the other key from "
                          "that entry by hand, then run again")
    lines = []
    for path, want, kind in ((KEY_FILE, 0o600, "file"), (directory, 0o700, "directory")):
        if kind == "directory" and KEY_FILE != DEFAULT_KEY_FILE:
            continue    # a directory somebody pointed TAVILY_SEARCH_KEY_FILE into is not ours to chmod
        line = tighten(path, want, kind, dry_run) if os.path.lexists(path) else None
        if line:
            lines.append(line)
    return (text or None), key, source, lines


def cmd_key(dry_run, entries_only=False):
    try:
        file_key, key, source, lines = settle(dry_run, entries_only)
    except Refused as exc:
        for text in str(exc).split("\n"):
            print(f"    {text}", file=sys.stderr)
        return 2
    except OSError as exc:
        print(f"    {exc}", file=sys.stderr)
        return 1
    for line in lines:
        print(f"    {line}")
    if file_key:
        print(f"    = {tilde(KEY_FILE)} (kept)")
        return 3
    if key is None:
        # On stdout: install.sh asks for the key on this line and no other.
        print("    no API key in any tavily entry" if entries_only
              else f"    no API key in {KEY_VAR} or in any tavily entry")
        return 2
    if dry_run:
        print(f"    would: {tilde(KEY_FILE)} written from {source}")
        return 0
    try:
        write_key(key)
    except Refused as exc:
        print(f"    {exc}", file=sys.stderr)
        return 2
    except OSError as exc:
        print(f"    {exc}", file=sys.stderr)
        return 1
    print(f"    {tilde(KEY_FILE)} written from {source}")
    return 0


def cmd_key_status():
    try:
        st = os.lstat(KEY_FILE)
    except OSError:
        print("missing")
        return 1
    if stat.S_ISLNK(st.st_mode):
        print("symlink")
        return 1
    if st.st_size == 0:
        print("missing")      # the proxy treats an empty file as no key
        return 1
    mode = st.st_mode & 0o777
    print("present 0600" if mode == 0o600 else f"present {mode:o}")
    return 0 if mode == 0o600 else 1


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
    if argv[:1] == ["key"]:
        if not set(argv[1:]) <= {"--dry-run", "--entries-only"}:
            print("usage: wire.py key [--dry-run] [--entries-only]", file=sys.stderr)
            return 1
        return cmd_key("--dry-run" in argv, "--entries-only" in argv)
    if argv[:1] == ["key-status"]:
        return cmd_key_status()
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
