#!/usr/bin/env bash
# tests/test_install.sh — install.sh, lib/wire.py and uninstall.sh.
#
#   bash tests/test_install.sh       every case, then a summary
#   bash tests/test_install.sh -q    failures and the summary only
#
# HOME is a temporary directory for every case: nothing here touches the real
# configuration. No network and no real npx: a stub named npx stands in on PATH,
# and every key is a made-up string. Most cases start with the key file already
# in place (fresh); the migration cases remove it first. stdin is /dev/null for
# every run except the one that gives install.sh a terminal.

set -uo pipefail

SRC="$(cd "$(dirname "$0")/.." && pwd)"
QUIET=0
[ "${1:-}" = "-q" ] && QUIET=1
TMP="$(mktemp -d)"
trap 'rm -r "$TMP"' EXIT
export PYTHONDONTWRITEBYTECODE=1
# The interpreter the assertions run under. The code under test (install.sh,
# lib/wire.py) keeps using python3, which may be an old one on purpose; parsing
# TOML in an assertion needs 3.11+ (tomllib), so point CHECK_PY at one:
#   PATH=/path/to/py310bin:$PATH CHECK_PY=/usr/bin/python3 bash tests/test_install.sh
CHECK_PY="${CHECK_PY:-python3}"
unset TAVILY_SEARCH_KEY_FILE
KEY="test-key-123"
RULE="tavily-search.md"
VERSION="$(sed -n 's/^VERSION = "\(.*\)"/\1/p' "$SRC/lib/wire.py")"
PKG="tavily-mcp@$VERSION"

mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/npx"
chmod +x "$TMP/bin/npx"

pass=0
fail=0
ok() { pass=$((pass + 1)); [ "$QUIET" -eq 1 ] || printf '  ok    %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL  %s — %s\n' "$1" "$2"; }
check() { # check NAME COMMAND... — ok when the command succeeds
    local name="$1"; shift
    if "$@" >"$TMP/chk" 2>&1; then ok "$name"; else no "$name" "$(head -3 "$TMP/chk")"; fi
}

H="$TMP/home"
PX="$H/.local/share/tavily-search/proxy.py"
KF="$H/.config/tavily-search/key"
BK="$H/.local/state/tavily-search/backups"
C="$H/.claude.json"
T="$H/.codex/config.toml"
O="$H/.config/opencode/opencode.json"
fresh() {
    [ -d "$H" ] && rm -r "$H"
    mkdir -p "$H/.claude" "$H/.codex" "$H/.config/opencode" "$H/.config/tavily-search"
    printf '%s\n' "$KEY" > "$KF"
    chmod 700 "$H/.config/tavily-search"
    chmod 600 "$KF"
    cat > "$C" <<EOF
{
  "numStartups": 7,
  "mcpServers": {
    "other": {"command": "other-server"},
    "tavily": {"type": "stdio", "command": "npx", "args": ["-y", "tavily-mcp@0.2.0"],
               "env": {"TAVILY_API_KEY": "$KEY", "DEFAULT_PARAMETERS": "{}", "OTHER": "1"},
               "startup_timeout_sec": 30}
  }
}
EOF
    cat > "$T" <<EOF
model = "gpt"

[mcp_servers.tavily]
command = "npx"
args = [
  "-y",
  "tavily-mcp",
]
startup_timeout_sec = 20

[mcp_servers.tavily.env]
TAVILY_API_KEY = "$KEY"
DEFAULT_PARAMETERS = "{}"
OTHER = "1"

[mcp_servers.context7]
url = "https://mcp.context7.com/mcp"

[features]
hooks = true
EOF
    cat > "$O" <<'EOF'
{
  "mcp": {
    "other": {"type": "local", "command": ["other-server"]}
  },
  "instructions": ["~/.config/opencode/instructions/other.md"]
}
EOF
    printf '@/somewhere/other.md\n' > "$H/.codex/AGENTS.md"
    ENVKEY="$KEY"
}
# The environment of every run: a temporary HOME, the stub npx, the test key in
# the variable the user's shell would have (ENVKEY; empty = no key in it; fresh
# resets it to the test key, a case that needs another sets it after fresh), no XDG
# override.
ENVKEY="$KEY"
KEYS_SEEN=0
# No run may print a key, whichever the source: checked on every output.
leaks() {
    local k
    for k in "$KEY" env-key-456 entry-key-789 typed-key-1 other-key 'a"b' wsp-one; do
        if grep -qF -- "$k" "$TMP/out"; then no "key printed" "$1 printed a key"; return; fi
    done
    KEYS_SEEN=$((KEYS_SEEN + 1))
}
run() {
    local script="$1" rc=0; shift
    env HOME="$H" PATH="$TMP/bin:$PATH" TAVILY_API_KEY="$ENVKEY" XDG_STATE_HOME='' XDG_DATA_HOME='' XDG_CONFIG_HOME='' \
        bash "$SRC/$script" "$@" > "$TMP/out" 2>&1 < /dev/null || rc=$?
    leaks "$script $*"
    return "$rc"
}
# wire.py, run the way install.sh runs it.
wkey() {
    local rc=0
    env HOME="$H" TAVILY_API_KEY="$ENVKEY" XDG_STATE_HOME='' XDG_DATA_HOME='' XDG_CONFIG_HOME='' \
        python3 "$SRC/lib/wire.py" "$@" > "$TMP/out" 2>&1 < /dev/null || rc=$?
    leaks "wire.py $*"
    return "$rc"
}
mode_of() { "$CHECK_PY" -c 'import os, sys; print(format(os.stat(sys.argv[1]).st_mode & 0o777, "o"))' "$1"; }
inst()   { run install.sh "$@"; }
uninst() { run uninstall.sh "$@"; }
# py FILE EXPR — evaluate EXPR with d = the parsed file (JSON or TOML); exit 1 when falsy.
# EXPR is always a literal written in this file, never input from elsewhere.
py() {
    "$CHECK_PY" - "$1" "$2" <<'PY'
import json, sys
path, expr = sys.argv[1], sys.argv[2]
raw = open(path, encoding="utf-8").read()
if path.endswith(".toml"):
    try:
        import tomllib
    except ImportError:
        try:
            import tomli as tomllib
        except ImportError:
            sys.exit("this check parses TOML and the interpreter running it has no tomllib "
                     "(Python 3.11+): set CHECK_PY to one, e.g. CHECK_PY=/usr/bin/python3")
    d = tomllib.loads(raw)
else:
    d = json.loads(raw)
r = eval(expr)
print(repr(r))
sys.exit(0 if r else 1)
PY
}
state() { (cd "$H" && find . -type f -not -path './.local/state/*' | sort | xargs cat); }
nbackups() { find "$BK" -type f 2>/dev/null | wc -l | tr -d ' '; }
ARGS="['$PX', 'npx', '-y', '$PKG']"

# ---------------------------------------------------------------- first run
fresh
if inst; then ok "first run finishes"; else no "first run" "$(tail -5 "$TMP/out")"; fi
cp "$TMP/out" "$TMP/out-first"
first="$(state)"
nb="$(nbackups)"
inst; inst
if [ "$first" = "$(state)" ]; then ok "three runs leave the same state"; else no "three runs" "$(diff <(echo "$first") <(state) | head)"; fi
check "second run reports nothing to do" grep -q "already current" "$TMP/out"
check "second run: no new backups" test "$nb" = "$(nbackups)"
check "first run made backups, outside the assistants' directories" test "$nb" -gt 0

check "claude: command and args" py "$C" "d['mcpServers']['tavily']['command'] == 'python3' and d['mcpServers']['tavily']['args'] == $ARGS"
check "claude: only OTHER left of env" py "$C" "d['mcpServers']['tavily']['env'] == {'OTHER': '1'}"
check "claude: other keys of the entry kept" py "$C" "d['mcpServers']['tavily']['type'] == 'stdio' and d['mcpServers']['tavily']['startup_timeout_sec'] == 30"
check "claude: other server and top-level key kept" py "$C" "d['mcpServers']['other'] == {'command': 'other-server'} and d['numStartups'] == 7"
check "claude: mcp.json not created when absent" test ! -e "$H/.claude/mcp.json"

check "codex: command and args" py "$T" "d['mcp_servers']['tavily']['command'] == 'python3' and d['mcp_servers']['tavily']['args'] == $ARGS"
check "codex: tools approved, no prompt per call" py "$T" "d['mcp_servers']['tavily']['default_tools_approval_mode'] == 'approve'"
check "codex: approval key written once" test "$(grep -c '^default_tools_approval_mode' "$T")" = 1
check "codex: extra key of the section kept" py "$T" "d['mcp_servers']['tavily']['startup_timeout_sec'] == 20"
check "codex: only OTHER left of env" py "$T" "d['mcp_servers']['tavily']['env'] == {'OTHER': '1'}"
check "codex: other sections kept" py "$T" "d['model'] == 'gpt' and d['mcp_servers']['context7'] and d['features']['hooks']"
check "codex: AGENTS.md references the rule once" test "$(grep -c "memories/$RULE" "$H/.codex/AGENTS.md")" = 1
check "codex: AGENTS.md keeps its other line" grep -q '^@/somewhere/other.md$' "$H/.codex/AGENTS.md"

check "opencode: local server, codemode off" py "$O" "d['mcp']['tavily'] == {'type': 'local', 'command': ['python3', '$PX', 'npx', '-y', '$PKG'], 'codemode': False}"
check "opencode: other server kept" py "$O" "d['mcp']['other']['command'] == ['other-server']"
check "opencode: rule listed after the existing one" py "$O" "d['instructions'] == ['~/.config/opencode/instructions/other.md', '~/.config/opencode/instructions/$RULE']"

check "proxy installed, identical to lib/proxy.py" cmp -s "$SRC/lib/proxy.py" "$PX"
for f in .claude/rules .codex/memories .config/opencode/instructions; do
    check "rule installed: $f" cmp -s "$SRC/rules/$RULE" "$H/$f/$RULE"
done
check "key file untouched" test "$(cat "$KF")" = "$KEY"
check "key string in no file but the key file and the backups" test -z "$(grep -rl --exclude-dir=backups --exclude=key -F "$KEY" "$H")"
check "key string not printed by the first run (the one that rewrites the entries)" test -z "$(grep -F "$KEY" "$TMP/out-first")"
check "key string not printed by the third run" test -z "$(grep -F "$KEY" "$TMP/out")"

# ---------------------------------------------------------------- entry shapes
fresh
printf '{"mcpServers": {"tavily": {"command": "npx", "env": {"TAVILY_API_KEY": "test-key-123", "DEFAULT_PARAMETERS": "{}"}}}}\n' > "$H/.claude/mcp.json"
inst
check "mcp.json present: entry updated there" py "$H/.claude/mcp.json" "d['mcpServers']['tavily']['args'] == $ARGS"
check "env left empty is removed" py "$H/.claude/mcp.json" "'env' not in d['mcpServers']['tavily']"

fresh
"$CHECK_PY" - "$O" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["mcp"]["tavily"] = {"type": "local", "command": ["npx"], "environment": {"TAVILY_API_KEY": "test-key-123", "DEFAULT_PARAMETERS": "{}", "OTHER": "1"}}
open(sys.argv[1], "w").write(json.dumps(d))
PY
ENVKEY=''
inst
check "opencode: only OTHER left of environment" py "$O" "d['mcp']['tavily']['environment'] == {'OTHER': '1'}"

# ---------------------------------------------------------------- mcp-tools layouts
# Parked or not, no tavily entry keeps the key: parking decides only whether the
# command of the active file is rewritten.
nokey() { test -z "$(grep -rl --exclude-dir=backups --exclude=key -F "$KEY" "$H")"; }
fresh
printf '{"mcpServers": {"x": {"command": "x"}}}\n' > "$H/.claude/mcp.json"
printf '{"mcpServers": {"tavily": {"command": "npx", "args": ["old"], "env": {"TAVILY_API_KEY": "test-key-123"}}}}\n' > "$H/.claude/mcp-disabled.json"
inst
check "claude parked: updated in mcp-disabled.json" py "$H/.claude/mcp-disabled.json" "d['mcpServers']['tavily']['args'] == $ARGS and 'env' not in d['mcpServers']['tavily']"
check "claude parked: not added to mcp.json" py "$H/.claude/mcp.json" "'tavily' not in d['mcpServers']"
check "claude parked: ~/.claude.json entry cleaned of the key, command left" py "$C" "d['mcpServers']['tavily'] == {'type': 'stdio', 'command': 'npx', 'args': ['-y', 'tavily-mcp@0.2.0'], 'env': {'OTHER': '1'}, 'startup_timeout_sec': 30}"
check "claude parked: key in no file" nokey
check "claude parked: said so" grep -q "parked in" "$TMP/out"

fresh
printf '{"mcpServers": {"tavily": {"command": "npx", "args": ["old"], "env": {"TAVILY_API_KEY": "%s", "DEFAULT_PARAMETERS": "{}"}}}}\n' "$KEY" > "$H/.claude/mcp.json"
printf '{"mcpServers": {"tavily": {"command": "npx", "args": ["old"]}}}\n' > "$H/.claude/mcp-disabled.json"
inst
check "claude parked: entry in mcp.json cleaned, command left" py "$H/.claude/mcp.json" "d['mcpServers']['tavily'] == {'command': 'npx', 'args': ['old']}"
check "claude parked, key in mcp.json: key in no file" nokey

fresh
cp "$T" "$H/.codex/mcp-disabled.toml"
ENVKEY=''
inst
check "codex parked: updated in mcp-disabled.toml" py "$H/.codex/mcp-disabled.toml" "d['mcp_servers']['tavily']['args'] == $ARGS and d['mcp_servers']['tavily']['env'] == {'OTHER': '1'}"
check "codex parked: config.toml entry cleaned of the key, command left" py "$T" "d['mcp_servers']['tavily']['command'] == 'npx' and d['mcp_servers']['tavily']['args'] == ['-y', 'tavily-mcp'] and d['mcp_servers']['tavily']['env'] == {'OTHER': '1'} and d['mcp_servers']['tavily']['startup_timeout_sec'] == 20"
check "codex parked: rest of config.toml kept" py "$T" "d['model'] == 'gpt' and d['mcp_servers']['context7'] and d['features']['hooks']"
check "codex parked: key in no file" nokey
before="$(cat "$T")"; inst
check "codex parked: second run changes nothing" test "$before" = "$(cat "$T")"

fresh
mv "$T" "$H/.codex/mcp-disabled.toml"
printf 'model = "gpt"\n' > "$T"
inst
check "codex parked: updated in mcp-disabled.toml" py "$H/.codex/mcp-disabled.toml" "d['mcp_servers']['tavily']['args'] == $ARGS and d['mcp_servers']['tavily']['env'] == {'OTHER': '1'}"
check "codex parked: not added to config.toml" py "$T" "'mcp_servers' not in d"

fresh
printf '[mcp_servers.tavily]\ncommand = "npx"\nenv = { TAVILY_API_KEY = "%s" }\n' "$KEY" > "$T"
printf '[mcp_servers.tavily]\ncommand = "npx"\n' > "$H/.codex/mcp-disabled.toml"
inst
check "codex parked: inline env with only the key — no env left, command kept" py "$T" "d['mcp_servers']['tavily'] == {'command': 'npx'}"
check "codex parked, inline env: key in no file" nokey
fresh
printf '[mcp_servers.tavily]\ncommand = "npx"\nenv.TAVILY_API_KEY = "%s"\nenv.OTHER = "1"\nenv.DEFAULT_PARAMETERS = "{}"\n' "$KEY" > "$T"
printf '[mcp_servers.tavily]\ncommand = "npx"\n' > "$H/.codex/mcp-disabled.toml"
inst
check "codex parked: dotted env — only OTHER left" py "$T" "d['mcp_servers']['tavily']['env'] == {'OTHER': '1'} and d['mcp_servers']['tavily']['command'] == 'npx'"
check "codex parked, dotted env: key in no file" nokey

fresh
python3 - "$O" "$KEY" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["mcp"]["tavily"] = {"type": "local", "command": ["npx"], "enabled": False, "environment": {"TAVILY_API_KEY": sys.argv[2]}}
open(sys.argv[1], "w").write(json.dumps(d))
PY
inst
check "opencode parked: enabled false kept" py "$O" "d['mcp']['tavily']['enabled'] is False and d['mcp']['tavily']['codemode'] is False"
check "opencode parked: key in no file" nokey

# ---------------------------------------------------------------- flags and edges
fresh
before="$(state)"
run install.sh --dry-run
check "--dry-run changes nothing" test "$before" = "$(state)"
check "--dry-run writes no backups" test "$(nbackups)" = 0
check "--dry-run says what it would do" grep -q "would" "$TMP/out"

fresh
inst --no-rule
check "--no-rule: no rule file" test ! -e "$H/.claude/rules/$RULE"
check "--no-rule: no instructions entry" py "$O" "len(d['instructions']) == 1"
check "--no-rule: no AGENTS.md line" test "$(cat "$H/.codex/AGENTS.md")" = "@/somewhere/other.md"
check "--no-rule: server still wired" py "$C" "d['mcpServers']['tavily']['args'] == $ARGS"

fresh
inst --ide opencode
check "--ide opencode: opencode wired" py "$O" "'tavily' in d['mcp']"
check "--ide opencode: claude untouched" py "$C" "d['mcpServers']['tavily']['args'] == ['-y', 'tavily-mcp@0.2.0']"

fresh
rm -r "$H/.codex"
inst
check "assistant missing: skipped, not created" test ! -e "$H/.codex"
check "assistant missing: reported" grep -q "codex: not installed here" "$TMP/out"

fresh
rm "$C" "$T" "$O"
inst
check "no config files yet: claude.json created" py "$C" "d['mcpServers']['tavily']['command'] == 'python3'"
check "no config files yet: config.toml created" py "$T" "d['mcp_servers']['tavily']['command'] == 'python3'"
check "no config files yet: opencode.json created" py "$O" "d['mcp']['tavily']['type'] == 'local'"

fresh
printf '{ broken' > "$O"
if inst; then no "broken opencode.json fails the run" "exit 0"; else ok "broken opencode.json fails the run"; fi
check "broken opencode.json left untouched" test "$(cat "$O")" = "{ broken"
check "others still wired despite one failure" py "$C" "d['mcpServers']['tavily']['args'] == $ARGS"

# A PATH with python3 and the base tools but no npx.
mkdir -p "$TMP/nonode" && ln -sf "$(command -v python3)" "$TMP/nonode/python3"
NONODE="$TMP/nonode:/usr/bin:/bin"
if ! PATH="$NONODE" command -v npx >/dev/null 2>&1; then
    fresh
    # "$BASH", not bash: the bash:3.2 image keeps it in /usr/local/bin.
    if HOME="$H" PATH="$NONODE" "$BASH" "$SRC/install.sh" > "$TMP/out" 2>&1; then
        no "no npx: install refuses" "exit 0"
    else
        ok "no npx: install refuses"
    fi
    check "no npx: names Node.js" grep -q "Node.js" "$TMP/out"
    check "no npx: nothing written" test ! -e "$H/.claude/rules/$RULE" -a ! -e "$PX"
    fresh
    HOME="$H" PATH="$NONODE" "$BASH" "$SRC/install.sh" --dry-run > "$TMP/out" 2>&1
    check "no npx, --dry-run: exits 0" test $? -eq 0
    check "no npx, --dry-run: shows the configuration changes" grep -q "would: server updated" "$TMP/out"
fi

# ---------------------------------------------------------------- codex shapes
# codex_shape BODY [install args] — config.toml holds BODY, install runs.
codex_shape() { fresh; printf '%b' "$1" > "$T"; inst "${@:2}"; }
one_table="len([l for l in open('$T') if l.strip().startswith('[mcp_servers') and 'tavily' in l and '.env' not in l]) == 1"

codex_shape '[mcp_servers.tavily] # search\ncommand = "npx"\nargs = ["tavily-mcp"]\n'
check "codex: header with a comment — valid, pinned" py "$T" "d['mcp_servers']['tavily']['args'] == $ARGS"
check "codex: header with a comment — one table" "$CHECK_PY" -I -c "import sys; sys.exit(0 if $one_table else 1)"
codex_shape '[ mcp_servers . "tavily" ]\n"command" = "npx"\n"args" = ["tavily-mcp"]\n'
check "codex: spaces and quotes in the header — valid, pinned" py "$T" "d['mcp_servers']['tavily']['args'] == $ARGS"
codex_shape '[mcp_servers.tavily]\ncommand = "npx"\nargs = ["tavily-mcp"]\nenv = { TAVILY_API_KEY = "test-key-123", DEFAULT_PARAMETERS = "{}", OTHER = "1" }\n'
check "codex: inline env — ours dropped, other kept" py "$T" "d['mcp_servers']['tavily']['env'] == {'OTHER': '1'}"
before="$(cat "$T")"; inst
check "codex: inline env, second run changes nothing" test "$before" = "$(cat "$T")"
codex_shape '[mcp_servers.tavily]\ncommand = "npx"\nargs = ["tavily-mcp"]\nenv = { TAVILY_API_KEY = "test-key-123" }\n'
check "codex: inline env with only ours — no env left" py "$T" "'env' not in d['mcp_servers']['tavily']"
codex_shape '[mcp_servers.tavily]\ncommand = "npx"\nenv.TAVILY_API_KEY = "test-key-123"\nenv.OTHER = "1"\n'
check "codex: dotted env keys — ours dropped, other kept" py "$T" "d['mcp_servers']['tavily']['env'] == {'OTHER': '1'}"
T4='[mcp_servers]\ntavily = { command = "npx", args = ["tavily-mcp"] }\n'
codex_shape "$T4"; rc=$?
check "codex: inline table — refused" test "$rc" -ne 0
check "codex: inline table — file unchanged" test "$(cat "$T")" = "$(printf '%b' "$T4")"
check "codex: inline table — says why" grep -q "inline" "$TMP/out"
check "codex: inline table — other assistants still wired" py "$C" "d['mcpServers']['tavily']['args'] == $ARGS"
fresh
printf '[mcp_servers.tavily] # search\ncommand = "npx"\n\n[features]\nhooks = true\n' > "$T"
uninst
check "codex: --remove finds a header with a comment" py "$T" "'mcp_servers' not in d and d['features']['hooks']"
fresh
printf '[features]\ntavily = true\n' > "$T"
inst
check "codex: tavily as a key of another table is not the server" py "$T" "d['features']['tavily'] is True and d['mcp_servers']['tavily']['command'] == 'python3'"
if python3 -c 'import tomllib' 2>/dev/null; then
    fresh
    printf 'model = "m"\n[broken\n' > "$T"
    inst; rc=$?
    check "codex: unparsable config.toml — refused" test "$rc" -ne 0
    check "codex: unparsable config.toml — unchanged" test "$(cat "$T")" = "$(printf 'model = "m"\n[broken\n')"
fi

# A value with an escaped quote and backslash survives the rewrite unchanged — on
# Python 3.8-3.10 the env is read by pattern, not by a parser.
codex_shape '[mcp_servers.tavily]\ncommand = "npx"\nenv = { OTHER = "a\\"b\\\\c", TAVILY_API_KEY = "test-key-123" }\n'
check "codex: inline env, escaped quote and backslash kept as they were" py "$T" "d['mcp_servers']['tavily']['env'] == {'OTHER': 'a\"b\\\\c'}"
before="$(cat "$T")"; inst
check "codex: inline env, escapes — second run changes nothing" test "$before" = "$(cat "$T")"

# Remove with no entry of ours leaves opencode.json alone, an empty "mcp" included.
fresh
printf '{"mcp": {}, "theme": "x"}\n' > "$O"
before="$(cat "$O")"
uninst
check "uninstall: opencode.json without our entry is not rewritten" test "$before" = "$(cat "$O")"

# A symlinked config stays a symlink; the target is what changes.
fresh
mv "$C" "$H/real-claude.json"
ln -s "$H/real-claude.json" "$C"
inst
check "claude.json as a symlink: still a symlink" test -L "$C"
check "claude.json as a symlink: target wired" py "$H/real-claude.json" "d['mcpServers']['tavily']['args'] == $ARGS"

# ---------------------------------------------------------------- remote entries
fresh
printf '{"mcpServers":{"tavily":{"type":"http","url":"https://example.invalid/mcp","headers":{"a":"b"}}}}\n' > "$C"
inst
check "claude: a remote entry becomes a local one" py "$C" "d['mcpServers']['tavily'] == {'command': 'python3', 'args': $ARGS}"

# ---------------------------------------------------------------- the key file
# Where the key comes from. Every case starts with the key file removed. The
# other holders of the key are told apart by value, so the source is visible in
# the file: env-key-456 (the variable), entry-key-789 (an entry).
nofile() { rm -r "$H/.config/tavily-search"; }
noentries() { printf '{}\n' > "$C"; printf 'model = "gpt"\n' > "$T"; printf '{}\n' > "$O"; }

fresh; nofile
inst; rc=$?
check "key from env: install finishes" test "$rc" -eq 0
check "key from env: file holds the key" test "$(cat "$KF")" = "$KEY"
check "key from env: file mode 0600" test "$(mode_of "$KF")" = 600
check "key from env: directory mode 0700" test "$(mode_of "$H/.config/tavily-search")" = 700
check "key from env: names the source" grep -q "written from TAVILY_API_KEY" "$TMP/out"
check "key from env: says the variable can leave the profile" grep -q "removed from your shell profile" "$TMP/out"
check "key from env: no entry holds the key" nokey
check "key from env: the backup of an entry that held it is named" grep -q "backup made by this run still holds the old key: ~/.local/state/tavily-search/backups" "$TMP/out"
inst
check "key from env: second run keeps the file" test "$(cat "$KF")" = "$KEY"
check "key from env: second run does not repeat the profile hint" test -z "$(grep "profile" "$TMP/out")"
check "key from env: second run does not name the backups" test -z "$(grep "old key" "$TMP/out")"

# A key in an entry that is not the key about to be used stops the install: the
# entry would lose it, and it would live on only in a backup.
sameas() { test "$before" = "$(state)" -a ! -e "$PX" -a "$(nbackups)" = 0; }
fresh; nofile
ENVKEY=env-key-456
before="$(state)"
inst; rc=$?
check "env key differs from an entry: exit 2" test "$rc" -eq 2
# shellcheck disable=SC2088  # the tilde is what install.sh prints
check "env key differs from an entry: names the claude file" grep -q "^    ~/.claude.json: a different Tavily key" "$TMP/out"
# shellcheck disable=SC2088
check "env key differs from an entry: names the codex file" grep -q "^    ~/.codex/config.toml: a different Tavily key" "$TMP/out"
check "env key differs from an entry: says what to do" grep -q "put the right key in ~/.config/tavily-search/key, or remove the other key from that entry by hand, then run again" "$TMP/out"
check "env key differs from an entry: no longer points at removing the entry" test -z "$(grep "or remove the entry" "$TMP/out")"
check "env key differs from an entry: nothing written, no proxy, no backup" sameas
check "env key differs from an entry: no key file" test ! -e "$KF"

fresh
printf 'other-key\n' > "$KF"
before="$(state)"
inst; rc=$?
check "key file differs from an entry: exit 2" test "$rc" -eq 2
check "key file differs from an entry: names a file" grep -q "a different Tavily key" "$TMP/out"
check "key file differs from an entry: nothing written, no proxy, no backup" sameas
check "key file kept" test "$(cat "$KF")" = other-key

fresh
printf 'other-key\n' > "$KF"
ENVKEY=env-key-456
before="$(state)"
inst; rc=$?
check "env and key file both differ from an entry: exit 2" test "$rc" -eq 2
check "env and key file both differ from an entry: nothing written" sameas

fresh; nofile
printf '{}\n' > "$C"
printf '{"mcpServers": {"tavily": {"command": "npx", "env": {"TAVILY_API_KEY": "entry-key-789"}}}}\n' > "$H/.claude/mcp-disabled.json"
ENVKEY=env-key-456
before="$(state)"
inst; rc=$?
check "a parked entry with another key than the env: exit 2" test "$rc" -eq 2
# shellcheck disable=SC2088
check "a parked entry with another key than the env: names it" grep -q "^    ~/.claude/mcp-disabled.json: a different Tavily key" "$TMP/out"
check "a parked entry with another key than the env: nothing written" sameas

fresh; nofile
ENVKEY=env-key-456
inst --dry-run; rc=$?
check "different key, --dry-run: exit 2 as well" test "$rc" -eq 2
check "different key, --dry-run: no key file" test ! -e "$KF"

fresh; nofile; noentries
ENVKEY=''
printf '{"mcpServers": {"tavily": {"command": "npx", "env": {"TAVILY_API_KEY": "%s"}}}}\n' "$KEY" > "$C"
printf '[mcp_servers.tavily]\ncommand = "npx"\n\n[mcp_servers.tavily.env]\nTAVILY_API_KEY = "entry-key-789"\n' > "$T"
before="$(state)"
inst; rc=$?
check "two entries with two keys, no other source: exit 2" test "$rc" -eq 2
check "two entries with two keys, no other source: nothing written" sameas
fresh; nofile
ENVKEY=env-key-456
sed -i.orig 's/test-key-123/env-key-456/' "$C" "$T" && rm "$C.orig" "$T.orig"
inst; rc=$?
check "env key equal to the entries: install proceeds" test "$rc" -eq 0 -a "$(cat "$KF")" = env-key-456

fresh; nofile; noentries
printf '{"mcpServers": {"tavily": {"command": "npx", "env": {"TAVILY_API_KEY": "%s"}}}}\n' "$KEY" > "$C"
ENVKEY=''
inst
check "key from claude entry: file holds it" test "$(cat "$KF")" = "$KEY"
check "key from claude entry: names the file" grep -q "written from ~/.claude.json" "$TMP/out"
check "key from claude entry: no profile hint" test -z "$(grep "profile" "$TMP/out")"
check "key from claude entry: no entry holds it" nokey
check "key from claude entry: backup named" grep -q "still holds the old key" "$TMP/out"

fresh; nofile
printf '{}\n' > "$C"
ENVKEY=''
inst
check "key from codex entry: file holds it" test "$(cat "$KF")" = "$KEY"
check "key from codex entry: names the file" grep -q "written from ~/.codex/config.toml" "$TMP/out"
check "key from codex entry: mode 0600" test "$(mode_of "$KF")" = 600
check "key from codex entry: no entry holds it afterwards" nokey
check "key from codex entry: other variable of env kept" py "$T" "d['mcp_servers']['tavily']['env'] == {'OTHER': '1'}"

fresh; nofile; noentries
printf '[mcp_servers.tavily]\ncommand = "npx"\nenv = { OTHER = "1", TAVILY_API_KEY = "a\\"b" }\n' > "$T"
ENVKEY=''
inst
check "key from codex inline env: read, escapes undone" test "$(cat "$KF")" = 'a"b'
fresh; nofile; noentries
printf '[mcp_servers.tavily]\ncommand = "npx"\nenv.TAVILY_API_KEY = '"'%s'"'\n' "$KEY" > "$T"
ENVKEY=''
inst
check "key from codex dotted env (literal string): read" test "$(cat "$KF")" = "$KEY"
fresh; nofile; noentries
printf '[mcp_servers.tavily]\ncommand = "npx"\n' > "$T"
printf '[mcp_servers.tavily]\ncommand = "npx"\n\n[mcp_servers.tavily.env]\nTAVILY_API_KEY = "%s"\n' "$KEY" > "$H/.codex/mcp-disabled.toml"
inst
check "key from a parked codex entry: read" test "$(cat "$KF")" = "$KEY"
check "key from a parked codex entry: gone from it" nokey
fresh; nofile; noentries
printf '{"mcpServers": {"tavily": {"command": "npx", "env": {"TAVILY_API_KEY": "%s"}}}}\n' "$KEY" > "$H/.claude/mcp-disabled.json"
ENVKEY=''
inst
check "key from a parked claude entry: read" test "$(cat "$KF")" = "$KEY"
check "key from a parked claude entry: gone from it" nokey
fresh; nofile; noentries
python3 - "$O" "$KEY" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["mcp"] = {"tavily": {"type": "local", "command": ["npx"], "environment": {"TAVILY_API_KEY": sys.argv[2]}}}
open(sys.argv[1], "w").write(json.dumps(d))
PY
inst
check "key from an opencode entry: read" test "$(cat "$KF")" = "$KEY"
check "key from an opencode entry: gone from it" nokey

# A reference is not a key.
fresh; nofile; noentries
# shellcheck disable=SC2016  # the ${...} is the point: a reference, not an expansion
printf '{"mcpServers": {"tavily": {"command": "npx", "env": {"TAVILY_API_KEY": "${TAVILY_API_KEY}"}}}}\n' > "$C"
# shellcheck disable=SC2016
printf '[mcp_servers.tavily]\ncommand = "npx"\n\n[mcp_servers.tavily.env]\nTAVILY_API_KEY = "${TAVILY_API_KEY}"\n' > "$T"
ENVKEY=''
before="$(state)"
inst; rc=$?
check "reference is not a key: exit 2" test "$rc" -eq 2
check "reference is not a key: says what to set" grep -q "set TAVILY_API_KEY or create" "$TMP/out"
# shellcheck disable=SC2088  # the tilde is what install.sh prints
check "reference is not a key: names the key file" grep -q "~/.config/tavily-search/key" "$TMP/out"
check "reference is not a key: no IDE file changed, nothing installed" test "$before" = "$(state)"
check "reference is not a key: no key file" test ! -e "$KF"
check "reference is not a key: no proxy" test ! -e "$PX"
check "reference is not a key: no backups" test "$(nbackups)" = 0
ENVKEY="$KEY"
inst
check "reference, then the variable set: the variable is the key" test "$(cat "$KF")" = "$KEY"

# No key at all, and --dry-run: reported, nothing written, no failure.
fresh; nofile; noentries
ENVKEY=''
inst --dry-run; rc=$?
check "no key, --dry-run: exit 0" test "$rc" -eq 0
check "no key, --dry-run: says it would ask" grep -q "would ask for the API key" "$TMP/out"
check "no key, --dry-run: no key file" test ! -e "$KF"
ENVKEY="$KEY"
fresh; nofile
inst --dry-run
check "key from env, --dry-run: no key file" test ! -e "$KF"
check "key from env, --dry-run: says where from" grep -q "would: .*written from TAVILY_API_KEY" "$TMP/out"

# A key file that is there wins over the variable and stays untouched; entries
# that hold the same key lose it.
fresh
printf 'other-key\n' > "$KF"
sed -i.orig 's/test-key-123/other-key/' "$C" "$T" && rm "$C.orig" "$T.orig"
ENVKEY=env-key-456
wkey key; rc=$?
check "existing key file wins: wire.py key exits 3" test "$rc" -eq 3
check "existing key file wins: untouched" test "$(cat "$KF")" = "other-key"
inst
check "existing key file wins: install leaves it" test "$(cat "$KF")" = "other-key"
check "existing key file wins: entries still lose their key" test -z "$(grep -rl --exclude-dir=backups --exclude=key -F other-key "$H")"
# An empty file counts as no key, and comes out 0600 whatever it was.
fresh
: > "$KF"; chmod 644 "$KF"
wkey key; rc=$?
check "empty key file: filled" test "$rc" -eq 0 -a "$(cat "$KF")" = "$KEY"
check "empty key file: mode 0600" test "$(mode_of "$KF")" = 600

# The key file is never followed through a link, and nothing is written for it.
fresh
mv "$KF" "$H/real-key"
ln -s "$H/real-key" "$KF"
before="$(state)"
inst; rc=$?
check "key path is a symlink: exit 2" test "$rc" -eq 2
# shellcheck disable=SC2088
check "key path is a symlink: says so" grep -q "~/.config/tavily-search/key is a symlink; not used" "$TMP/out"
check "key path is a symlink: nothing written, no proxy, no backup" sameas
fresh
: > "$H/real-key"; chmod 644 "$H/real-key"
rm "$KF"
ln -s "$H/real-key" "$KF"
wkey key; rc=$?
check "symlink to an empty file: exit 2" test "$rc" -eq 2
check "symlink to an empty file: the target is not written" test ! -s "$H/real-key"
check "symlink to an empty file: the target keeps its mode" test "$(mode_of "$H/real-key")" = 644
wkey key-status; rc=$?
check "key-status: a symlink is not present" test "$rc" -ne 0 -a "$(cat "$TMP/out")" = "symlink"
fresh
mv "$H/.config/tavily-search" "$H/elsewhere"
ln -s "$H/elsewhere" "$H/.config/tavily-search"
wkey key; rc=$?
check "key directory is a symlink: exit 2" test "$rc" -eq 2
# shellcheck disable=SC2088
check "key directory is a symlink: says so" grep -q "~/.config/tavily-search is a symlink; not used" "$TMP/out"

# A key file the proxy could not read (not UTF-8) is refused here too.
fresh; noentries
printf '\377\376 not utf-8\n' > "$KF"
before="$(state)"
inst; rc=$?
check "key file that is not UTF-8: exit 2" test "$rc" -eq 2
check "key file that is not UTF-8: says why" grep -q "not valid UTF-8; not used" "$TMP/out"
check "key file that is not UTF-8: nothing written, no proxy, no backup" sameas

# Whitespace inside a key: refused, and the message does not hold it.
fresh; nofile
ENVKEY="wsp-one wsp-two"
wkey key; rc=$?
check "key with a space, from the variable: exit 2" test "$rc" -eq 2
check "key with a space, from the variable: says why" grep -q "whitespace" "$TMP/out"
check "key with a space, from the variable: no key file" test ! -e "$KF"
ENVKEY="$(printf 'wsp-one\nwsp-two')"
wkey key; rc=$?
check "key with a newline, from the variable: exit 2" test "$rc" -eq 2 -a ! -e "$KF"
ENVKEY="$(printf 'wsp-one\twsp-two')"
wkey key; rc=$?
check "key with a tab, from the variable: exit 2" test "$rc" -eq 2 -a ! -e "$KF"
fresh
printf 'wsp-one wsp-two\n' > "$KF"
sed -i.orig 's/test-key-123/wsp-one wsp-two/' "$C" "$T" && rm "$C.orig" "$T.orig"
before="$(state)"
inst; rc=$?
check "key file with a space inside: exit 2" test "$rc" -eq 2
check "key file with a space inside: nothing written" sameas
fresh; nofile; noentries
python3 - "$C" <<'PY'
import json, sys
open(sys.argv[1], "w").write(json.dumps({"mcpServers": {"tavily": {"command": "npx", "env": {"TAVILY_API_KEY": "wsp-one\nwsp-two"}}}}))
PY
ENVKEY=''
wkey key; rc=$?
check "key with a newline, from an entry: exit 2, no key file" test "$rc" -eq 2 -a ! -e "$KF"
fresh
printf '  %s\n\n' "$KEY" > "$KF"
wkey key; rc=$?
check "blanks around the key are not a defect" test "$rc" -eq 3

# A wider mode on an existing key file or its directory is closed, with a line.
fresh
chmod 644 "$KF"
inst; rc=$?
check "key file 0644: install finishes" test "$rc" -eq 0
check "key file 0644: set to 0600" test "$(mode_of "$KF")" = 600
check "key file 0644: one line says so" test "$(grep -c "key file mode was 644, set to 600" "$TMP/out")" = 1
inst
check "key file 0600: no such line again" test -z "$(grep "mode was" "$TMP/out")"
fresh
chmod 755 "$H/.config/tavily-search"
inst; rc=$?
check "key directory 0755: install finishes" test "$rc" -eq 0
check "key directory 0755: set to 0700" test "$(mode_of "$H/.config/tavily-search")" = 700
check "key directory 0755: one line says so" test "$(grep -c "key directory mode was 755, set to 700" "$TMP/out")" = 1
fresh
chmod 644 "$KF"
inst --dry-run
check "key file 0644, --dry-run: mode left" test "$(mode_of "$KF")" = 644
check "key file 0644, --dry-run: says what it would do" grep -q "would: .*mode was 644, set to 600" "$TMP/out"
if [ "$(id -u)" -eq 0 ]; then
    fresh
    chmod 644 "$KF"; chown 65534 "$KF"
    before="$(state)"
    inst; rc=$?
    check "key file 0644, not ours: exit 2" test "$rc" -eq 2
    # shellcheck disable=SC2088
    check "key file 0644, not ours: names the path" grep -q "~/.config/tavily-search/key" "$TMP/out"
    check "key file 0644, not ours: mode left, nothing written" test "$(mode_of "$KF")" = 644 -a ! -e "$PX"
fi

# The key reaches the disk before any entry is rewritten: the file and its
# directory are fsynced.
fresh; nofile
HOME="$H" TAVILY_API_KEY="$KEY" XDG_CONFIG_HOME='' python3 - "$SRC/lib" > "$TMP/out" 2>&1 <<'PY'
import os, stat, sys
sys.path.insert(0, sys.argv[1])
import wire
seen = []
real = os.fsync
def spy(fd):
    seen.append("dir" if stat.S_ISDIR(os.fstat(fd).st_mode) else "file")
    return real(fd)
os.fsync = spy
rc = wire.main(["key"])
print(rc, seen)
sys.exit(0 if rc == 0 and seen == ["file", "dir"] else 1)
PY
check "key file written: file, then its directory, fsynced" test $? -eq 0

# key-status
fresh
wkey key-status; rc=$?
check "key-status: present 0600" test "$rc" -eq 0 -a "$(cat "$TMP/out")" = "present 0600"
chmod 644 "$KF"
wkey key-status; rc=$?
check "key-status: present 644, exit non-zero" test "$rc" -ne 0 -a "$(cat "$TMP/out")" = "present 644"
rm "$KF"
wkey key-status; rc=$?
check "key-status: missing, exit non-zero" test "$rc" -ne 0 -a "$(cat "$TMP/out")" = "missing"
wkey key --bogus; rc=$?
check "wire.py key: an unknown argument is refused" test "$rc" -eq 1

# With a terminal on stdin and no key anywhere, install.sh asks, and does not echo.
fresh; nofile; noentries
"$CHECK_PY" - "$SRC/install.sh" "$H" "$TMP/bin" "$TMP/out" <<'PY'
import os, pty, select, sys
script, home, bindir, outfile = sys.argv[1:5]
env = {k: v for k, v in os.environ.items() if k != "TAVILY_API_KEY"}
env.update(HOME=home, PATH=bindir + ":" + env["PATH"], XDG_STATE_HOME="", XDG_DATA_HOME="", XDG_CONFIG_HOME="")
pid, fd = pty.fork()
if pid == 0:
    os.execvpe("bash", ["bash", script], env)
buf, sent = b"", False
while True:
    r, _, _ = select.select([fd], [], [], 20)
    if not r:
        break
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    buf += chunk
    if not sent and b"(not shown)" in buf:
        os.write(fd, b"typed-key-1\n")
        sent = True
_, status = os.waitpid(pid, 0)
open(outfile, "wb").write(buf)
sys.exit(os.waitstatus_to_exitcode(status) if hasattr(os, "waitstatus_to_exitcode") else (status >> 8))
PY
rc=$?
leaks "install.sh on a terminal"
check "terminal: install finishes" test "$rc" -eq 0
check "terminal: key file holds the typed key" test "$(cat "$KF")" = "typed-key-1"
check "terminal: mode 0600" test "$(mode_of "$KF")" = 600
check "terminal: no profile hint for a typed key" test -z "$(grep "profile" "$TMP/out")"
check "terminal: the entries are wired" py "$C" "d['mcpServers']['tavily']['args'] == $ARGS"

# ---------------------------------------------------------------- TAVILY_SEARCH_KEY_FILE
# The proxy reads the variable at every start, and the assistants do not inherit
# the shell the installer ran in: the entry has to carry the path.
ALT="$H/alt/key"
ALT2="$H/alt2/key"
env_of() { # env_of FILE — the env of the tavily entry the proxy is started with
    "$CHECK_PY" -c 'import json, sys; print(json.load(open(sys.argv[1]))["mcpServers"]["tavily"]["env"]["TAVILY_SEARCH_KEY_FILE"])' "$1"
}
fresh; noentries
ENVKEY=env-key-456
TAVILY_SEARCH_KEY_FILE="$ALT" inst; rc=$?
check "TAVILY_SEARCH_KEY_FILE: install finishes" test "$rc" -eq 0
check "TAVILY_SEARCH_KEY_FILE: the key is written there" test "$(cat "$ALT")" = env-key-456 -a "$(mode_of "$ALT")" = 600
check "TAVILY_SEARCH_KEY_FILE: the default key file is not touched" test "$(cat "$KF")" = "$KEY"
check "TAVILY_SEARCH_KEY_FILE: claude entry records the path" py "$C" "d['mcpServers']['tavily']['env'] == {'TAVILY_SEARCH_KEY_FILE': '$ALT'}"
check "TAVILY_SEARCH_KEY_FILE: codex entry records the path" py "$T" "d['mcp_servers']['tavily']['env'] == {'TAVILY_SEARCH_KEY_FILE': '$ALT'}"
check "TAVILY_SEARCH_KEY_FILE: opencode entry records the path" py "$O" "d['mcp']['tavily']['environment'] == {'TAVILY_SEARCH_KEY_FILE': '$ALT'}"
# Started the way an assistant starts it: the entry's env and nothing else.
kfv="$(env_of "$C")"
env -i PATH="$PATH" HOME="$H" TAVILY_SEARCH_KEY_FILE="$kfv" FAKE_KEY_OUT="$TMP/ks" \
    python3 "$PX" python3 "$SRC/tests/fake_tavily.py" < /dev/null > "$TMP/pout" 2>&1
check "TAVILY_SEARCH_KEY_FILE: the proxy started with the entry's env reads that file" test "$(cat "$TMP/ks")" = env-key-456
env -i PATH="$PATH" HOME="$H" FAKE_KEY_OUT="$TMP/ks" python3 "$PX" python3 "$SRC/tests/fake_tavily.py" < /dev/null > "$TMP/pout" 2>&1
check "TAVILY_SEARCH_KEY_FILE: ... and without it the default file, a different key" test "$(cat "$TMP/ks")" = "$KEY"
before="$(state)"
TAVILY_SEARCH_KEY_FILE="$ALT" inst
check "TAVILY_SEARCH_KEY_FILE: a second run changes nothing" test "$before" = "$(state)"
check "TAVILY_SEARCH_KEY_FILE: ... and says so" grep -q "already current" "$TMP/out"
wire_check() { # wire_check IDE [path] — wire.py IDE --check with TAVILY_SEARCH_KEY_FILE set to path, or unset
    local rc=0
    if [ -n "${2:-}" ]; then
        env HOME="$H" XDG_STATE_HOME='' XDG_DATA_HOME='' XDG_CONFIG_HOME='' TAVILY_SEARCH_KEY_FILE="$2" python3 "$SRC/lib/wire.py" "$1" --check > "$TMP/out" 2>&1 || rc=$?
    else
        env HOME="$H" XDG_STATE_HOME='' XDG_DATA_HOME='' XDG_CONFIG_HOME='' python3 "$SRC/lib/wire.py" "$1" --check > "$TMP/out" 2>&1 || rc=$?
    fi
    return "$rc"
}
for ide in claude codex opencode; do
    wire_check "$ide" "$ALT"; rc=$?
    check "TAVILY_SEARCH_KEY_FILE: $ide --check, same path — current" test "$rc" -eq 0
    wire_check "$ide" "$ALT2"; rc=$?
    check "TAVILY_SEARCH_KEY_FILE: $ide --check, another path — behind" test "$rc" -eq 4
    wire_check "$ide"; rc=$?
    check "TAVILY_SEARCH_KEY_FILE: $ide --check, variable unset — behind" test "$rc" -eq 4
done
TAVILY_SEARCH_KEY_FILE="$ALT2" inst; rc=$?
check "TAVILY_SEARCH_KEY_FILE: another path — install finishes" test "$rc" -eq 0
check "TAVILY_SEARCH_KEY_FILE: another path — entries follow" py "$C" "d['mcpServers']['tavily']['env'] == {'TAVILY_SEARCH_KEY_FILE': '$ALT2'}"
inst
check "TAVILY_SEARCH_KEY_FILE unset again: claude entry has no env" py "$C" "'env' not in d['mcpServers']['tavily']"
check "TAVILY_SEARCH_KEY_FILE unset again: codex entry has no env" py "$T" "'env' not in d['mcp_servers']['tavily']"
check "TAVILY_SEARCH_KEY_FILE unset again: opencode entry has no environment" py "$O" "'environment' not in d['mcp']['tavily']"
for ide in claude codex opencode; do
    wire_check "$ide"; rc=$?
    check "TAVILY_SEARCH_KEY_FILE unset again: $ide --check — current" test "$rc" -eq 0
done

# Other variables of the env stay, in every shape Codex allows.
fresh
TAVILY_SEARCH_KEY_FILE="$ALT" inst
check "TAVILY_SEARCH_KEY_FILE: claude env keeps OTHER" py "$C" "d['mcpServers']['tavily']['env'] == {'OTHER': '1', 'TAVILY_SEARCH_KEY_FILE': '$ALT'}"
check "TAVILY_SEARCH_KEY_FILE: codex env keeps OTHER" py "$T" "d['mcp_servers']['tavily']['env'] == {'OTHER': '1', 'TAVILY_SEARCH_KEY_FILE': '$ALT'}"
check "TAVILY_SEARCH_KEY_FILE: the variable is written once" test "$(grep -c '^TAVILY_SEARCH_KEY_FILE' "$T")" = 1
inst
check "TAVILY_SEARCH_KEY_FILE unset again: claude env keeps OTHER only" py "$C" "d['mcpServers']['tavily']['env'] == {'OTHER': '1'}"
check "TAVILY_SEARCH_KEY_FILE unset again: codex env keeps OTHER only" py "$T" "d['mcp_servers']['tavily']['env'] == {'OTHER': '1'}"
for shape in inline dotted table; do
    case "$shape" in
        inline) body='env = { TAVILY_SEARCH_KEY_FILE = "/old/key", OTHER = "1" }\n' ;;
        dotted) body='env.TAVILY_SEARCH_KEY_FILE = "/old/key"\nenv.OTHER = "1"\n' ;;
        table)  body='\n[mcp_servers.tavily.env]\nTAVILY_SEARCH_KEY_FILE = "/old/key"\nOTHER = "1"\n' ;;
    esac
    codex_shape '[mcp_servers.tavily]\ncommand = "npx"\n'"$body"
    check "TAVILY_SEARCH_KEY_FILE: stale path in Codex ($shape env), variable unset — removed, OTHER kept" py "$T" "d['mcp_servers']['tavily']['env'] == {'OTHER': '1'}"
    fresh; printf '%b' '[mcp_servers.tavily]\ncommand = "npx"\n'"$body" > "$T"; TAVILY_SEARCH_KEY_FILE="$ALT" inst
    check "TAVILY_SEARCH_KEY_FILE: stale path in Codex ($shape env), variable set — replaced" py "$T" "d['mcp_servers']['tavily']['env'] == {'OTHER': '1', 'TAVILY_SEARCH_KEY_FILE': '$ALT'}"
done
ENVKEY="$KEY"

# ---------------------------------------------------------------- flags and wire.py
run install.sh --ide; rc=$?
check "install --ide without a value: exit 2" test "$rc" -eq 2
check "install --ide without a value: says so" grep -q "needs a value" "$TMP/out"
run uninstall.sh --ide; rc=$?
check "uninstall --ide without a value: exit 2" test "$rc" -eq 2
check "uninstall --help ends on its header" test "$(bash "$SRC/uninstall.sh" --help | tail -1 | cut -c1-3)" != "set"
check "wire.py package" test "$(python3 "$SRC/lib/wire.py" package)" = "$PKG"
check "wire.py proxy" test "$(HOME="$H" XDG_DATA_HOME='' python3 "$SRC/lib/wire.py" proxy)" = "$PX"
fresh
HOME="$H" XDG_STATE_HOME='' XDG_DATA_HOME='' python3 "$SRC/lib/wire.py" claude --check > "$TMP/out" 2>&1; rc=$?
check "wire.py --check: exit 4 when something would change" test "$rc" -eq 4
inst
HOME="$H" XDG_STATE_HOME='' XDG_DATA_HOME='' python3 "$SRC/lib/wire.py" claude --check > "$TMP/out" 2>&1; rc=$?
check "wire.py --check: exit 0 when current" test "$rc" -eq 0
rm -r "$H/.codex"
HOME="$H" python3 "$SRC/lib/wire.py" codex > "$TMP/out" 2>&1; rc=$?
check "wire.py: assistant not set up exits 3" test "$rc" -eq 3

# ---------------------------------------------------------------- XDG paths
fresh
env HOME="$H" PATH="$TMP/bin:$PATH" XDG_DATA_HOME="$TMP/xdg-data" XDG_STATE_HOME="$TMP/xdg-state" \
    bash "$SRC/install.sh" > "$TMP/out" 2>&1
check "XDG_DATA_HOME: proxy installed there" cmp -s "$SRC/lib/proxy.py" "$TMP/xdg-data/tavily-search/proxy.py"
check "XDG_DATA_HOME: entry points there" py "$C" "d['mcpServers']['tavily']['args'][0] == '$TMP/xdg-data/tavily-search/proxy.py'"
check "XDG_STATE_HOME: backups go there" test -d "$TMP/xdg-state/tavily-search/backups"

# ---------------------------------------------------------------- uninstall
# install.sh overwrites a differing rule in all three assistants: three backups.
fresh
inst
for d in .claude/rules .codex/memories .config/opencode/instructions; do echo "# edit $d" >> "$H/$d/$RULE"; done
inst
check "install: three edited rules, three backups" test "$(find "$BK" -type f -name "*-$RULE.bak.*" | wc -l | tr -d ' ')" = 3
check "install: each backup holds its own edit" test "$(grep -l '^# edit ' "$BK"/*-"$RULE".bak.* | wc -l | tr -d ' ')" = 3

fresh
inst
echo "# my note claude" >> "$H/.claude/rules/$RULE"
echo "# my note codex" >> "$H/.codex/memories/$RULE"
echo "# my note opencode" >> "$H/.config/opencode/instructions/$RULE"
echo "# my proxy edit" >> "$PX"
if uninst; then ok "uninstall finishes"; else no "uninstall" "$(tail -5 "$TMP/out")"; fi
for ide in claude codex opencode; do
    check "uninstall: the $ide rule edit has its own backup" test "$(grep -l "# my note $ide\$" "$BK/$ide-$RULE".bak.* 2>/dev/null | wc -l | tr -d ' ')" = 1
done
check "uninstall: three rule backups, no more" test "$(find "$BK" -type f -name "*-$RULE.bak.*" | wc -l | tr -d ' ')" = 3
check "uninstall: an edited proxy is backed up first" test "$(grep -l '# my proxy edit' "$BK"/proxy.py.bak.* 2>/dev/null | wc -l | tr -d ' ')" = 1
check "key string not printed by uninstall" test -z "$(grep -F "$KEY" "$TMP/out")"
check "uninstall: claude entry gone, other kept" py "$C" "'tavily' not in d['mcpServers'] and 'other' in d['mcpServers']"
check "uninstall: codex section gone, rest kept" py "$T" "'tavily' not in d['mcp_servers'] and d['features']['hooks']"
check "uninstall: opencode entry and rule gone" py "$O" "'tavily' not in d['mcp'] and len(d['instructions']) == 1"
check "uninstall: AGENTS.md line gone" test "$(cat "$H/.codex/AGENTS.md")" = "@/somewhere/other.md"
check "uninstall: proxy gone" test ! -e "$PX"
check "uninstall: rule files gone" test ! -e "$H/.claude/rules/$RULE" -a ! -e "$H/.codex/memories/$RULE" -a ! -e "$H/.config/opencode/instructions/$RULE"
check "uninstall: key file kept" test "$(cat "$KF")" = "$KEY"
check "uninstall: backups kept" test -d "$BK"
after="$(state)"
uninst
check "second uninstall changes nothing" test "$after" = "$(state)"

inst
before="$(state)"
uninst --dry-run
check "uninstall --dry-run changes nothing" test "$before" = "$(state)"
uninst --purge-key
check "uninstall --purge-key: key file gone" test ! -e "$KF"
check "uninstall --purge-key: nothing else of the key left outside backups" test -z "$(grep -rl --exclude-dir=backups -F "$KEY" "$H")"

fresh
inst
uninst --ide claude
check "uninstall --ide: proxy stays while other assistants use it" test -e "$PX"
check "uninstall --ide claude: codex entry stays" py "$T" "'tavily' in d['mcp_servers']"

# uninstall takes the key out of the entries, so it checks the key as install
# does: a key the key file does not hold is saved first, a different one stops it.
fresh; nofile
ENVKEY=''
uninst; rc=$?
check "uninstall, no key file, entries hold a key: finishes" test "$rc" -eq 0
check "uninstall, no key file: the key file holds the key" test "$(cat "$KF")" = "$KEY"
check "uninstall, no key file: mode 0600, directory 0700" test "$(mode_of "$KF")" = 600 -a "$(mode_of "$H/.config/tavily-search")" = 700
check "uninstall, no key file: says where it came from" grep -q "written from ~/.claude.json" "$TMP/out"
check "uninstall, no key file: the entries are gone" py "$C" "'tavily' not in d['mcpServers']"
check "uninstall, no key file: the codex entry is gone" py "$T" "'tavily' not in d['mcp_servers']"
check "uninstall, no key file: names the backups that hold the old key" grep -q "backup made by this run still holds the old key: ~/.local/state/tavily-search/backups" "$TMP/out"
check "uninstall, no key file: the key is in the key file and the backups only" nokey

fresh
ENVKEY=''
uninst; rc=$?
check "uninstall, key file equal to the entries: finishes" test "$rc" -eq 0 -a "$(cat "$KF")" = "$KEY"
check "uninstall, key file equal to the entries: nothing is written to it" test -z "$(grep "written from" "$TMP/out")"
check "uninstall, key file equal to the entries: the entries are gone" py "$C" "'tavily' not in d['mcpServers']"

fresh; nofile
ENVKEY=''
before="$(state)"
uninst --dry-run; rc=$?
check "uninstall --dry-run, no key file: exit 0" test "$rc" -eq 0
check "uninstall --dry-run, no key file: says it would save the key" grep -q "would: .*written from ~/.claude.json" "$TMP/out"
check "uninstall --dry-run, no key file: nothing written" test "$before" = "$(state)" -a ! -e "$KF" -a "$(nbackups)" = 0

for flag in plain --purge-key --dry-run; do
    fresh
    mkdir -p "$(dirname "$PX")"; echo '# proxy' > "$PX"
    printf 'other-key\n' > "$KF"
    ENVKEY=''
    before="$(state)"
    if [ "$flag" = plain ]; then uninst; rc=$?; else uninst "$flag"; rc=$?; fi
    check "uninstall $flag, key file differs from an entry: exit 2" test "$rc" -eq 2
    # shellcheck disable=SC2088
    check "uninstall $flag, differing key: names the claude file" grep -q "^    ~/.claude.json: a different Tavily key" "$TMP/out"
    # shellcheck disable=SC2088
    check "uninstall $flag, differing key: names the codex file" grep -q "^    ~/.codex/config.toml: a different Tavily key" "$TMP/out"
    check "uninstall $flag, differing key: says what to do" grep -q "put the right key in ~/.config/tavily-search/key, or remove the other key from that entry by hand, then run again" "$TMP/out"
    check "uninstall $flag, differing key: nothing removed, no backup" test "$before" = "$(state)" -a "$(nbackups)" = 0
    check "uninstall $flag, differing key: the key file stays" test "$(cat "$KF")" = other-key
done

fresh; nofile
sed -i.orig 's/test-key-123/other-key/' "$T" && rm "$T.orig"
ENVKEY=''
before="$(state)"
uninst; rc=$?
check "uninstall, two entries with two keys, no key file: exit 2, nothing removed, no key file" test "$rc" -eq 2 -a "$before" = "$(state)" -a ! -e "$KF"

# An environment variable is not an entry: uninstall does not write a key file for it.
fresh; nofile; noentries
ENVKEY=env-key-456
uninst; rc=$?
check "uninstall, key only in the variable: finishes, no key file written" test "$rc" -eq 0 -a ! -e "$KF"
ENVKEY="$KEY"

check "key never printed: every run was checked ($KEYS_SEEN runs)" test "$KEYS_SEEN" -gt 60
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
