#!/usr/bin/env bash
# tests/test_install.sh — install.sh, lib/wire.py and uninstall.sh.
#
#   bash tests/test_install.sh       every case, then a summary
#   bash tests/test_install.sh -q    failures and the summary only
#
# HOME is a temporary directory for every case: nothing here touches the real
# configuration. No network and no real npx: a stub named npx stands in on PATH,
# and the key is a made-up string. The key file is prepared by the test here;
# install.sh does not write it yet.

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
}
# The environment of every run: a temporary HOME, the stub npx, the test key in
# the variable the user's shell would have, no XDG override.
run() {
    local script="$1"; shift
    env HOME="$H" PATH="$TMP/bin:$PATH" TAVILY_API_KEY="$KEY" XDG_STATE_HOME='' XDG_DATA_HOME='' XDG_CONFIG_HOME='' \
        bash "$SRC/$script" "$@" > "$TMP/out" 2>&1
}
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
printf '{"mcpServers": {"tavily": {"command": "npx", "env": {"TAVILY_API_KEY": "x", "DEFAULT_PARAMETERS": "{}"}}}}\n' > "$H/.claude/mcp.json"
inst
check "mcp.json present: entry updated there" py "$H/.claude/mcp.json" "d['mcpServers']['tavily']['args'] == $ARGS"
check "env left empty is removed" py "$H/.claude/mcp.json" "'env' not in d['mcpServers']['tavily']"

fresh
"$CHECK_PY" - "$O" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["mcp"]["tavily"] = {"type": "local", "command": ["npx"], "environment": {"TAVILY_API_KEY": "x", "DEFAULT_PARAMETERS": "{}", "OTHER": "1"}}
open(sys.argv[1], "w").write(json.dumps(d))
PY
inst
check "opencode: only OTHER left of environment" py "$O" "d['mcp']['tavily']['environment'] == {'OTHER': '1'}"

# ---------------------------------------------------------------- mcp-tools layouts
# Parked or not, no tavily entry keeps the key: parking decides only whether the
# command of the active file is rewritten.
nokey() { test -z "$(grep -rl --exclude-dir=backups --exclude=key -F "$KEY" "$H")"; }
fresh
printf '{"mcpServers": {"x": {"command": "x"}}}\n' > "$H/.claude/mcp.json"
printf '{"mcpServers": {"tavily": {"command": "npx", "args": ["old"], "env": {"TAVILY_API_KEY": "x"}}}}\n' > "$H/.claude/mcp-disabled.json"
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
codex_shape '[mcp_servers.tavily]\ncommand = "npx"\nargs = ["tavily-mcp"]\nenv = { TAVILY_API_KEY = "x", DEFAULT_PARAMETERS = "{}", OTHER = "1" }\n'
check "codex: inline env — ours dropped, other kept" py "$T" "d['mcp_servers']['tavily']['env'] == {'OTHER': '1'}"
before="$(cat "$T")"; inst
check "codex: inline env, second run changes nothing" test "$before" = "$(cat "$T")"
codex_shape '[mcp_servers.tavily]\ncommand = "npx"\nargs = ["tavily-mcp"]\nenv = { TAVILY_API_KEY = "x" }\n'
check "codex: inline env with only ours — no env left" py "$T" "'env' not in d['mcp_servers']['tavily']"
codex_shape '[mcp_servers.tavily]\ncommand = "npx"\nenv.TAVILY_API_KEY = "x"\nenv.OTHER = "1"\n'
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
codex_shape '[mcp_servers.tavily]\ncommand = "npx"\nenv = { OTHER = "a\\"b\\\\c", TAVILY_API_KEY = "x" }\n'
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

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
