#!/usr/bin/env bash
# tests/test_proxy.sh — lib/proxy.py against a fake tavily-mcp.
#
#   bash tests/test_proxy.sh       every case, then a summary
#   bash tests/test_proxy.sh -q    failures and the summary only
#
# No network and no npx: tests/fake_tavily.py stands in for the server, and the
# key is a made-up string in a temporary file.
set -uo pipefail

SRC="$(cd "$(dirname "$0")/.." && pwd)"
QUIET=0
[ "${1:-}" = "-q" ] && QUIET=1
TMP="$(mktemp -d)"
trap 'rm -r "$TMP"' EXIT
export PYTHONDONTWRITEBYTECODE=1
KEY="test-key-123"
export TAVILY_SEARCH_KEY_FILE="$TMP/key"     # never the real key of this machine
printf '%s\n' "$KEY" > "$TMP/key"
export FAKE_LOG="$TMP/log"
export FAKE_KEY_OUT="$TMP/key-seen"
PROXY="$SRC/lib/proxy.py"
FAKE="$SRC/tests/fake_tavily.py"

pass=0
fail=0
ok() { pass=$((pass + 1)); [ "$QUIET" -eq 1 ] || printf '  ok    %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL  %s — %s\n' "$1" "$2"; }
check() {
    local name="$1"; shift
    if "$@" >"$TMP/chk" 2>&1; then ok "$name"; else no "$name" "$(head -3 "$TMP/chk")"; fi
}

# run_proxy <proxy args…>; requests on stdin. Leaves stdout in $TMP/out, stderr
# in $TMP/err, the log of what the server received in $FAKE_LOG, the replies
# by id (as JSON) in $TMP/by_id.json, and the proxy's exit status in $rc.
run_proxy() {
    rm -f "$FAKE_LOG" "$FAKE_KEY_OUT"
    timeout 20 python3 "$PROXY" "$@" > "$TMP/out" 2> "$TMP/err"
    rc=$?
    python3 - "$TMP/out" "$TMP/by_id.json" <<'PY'
import json, sys
by_id = {}
for line in open(sys.argv[1]):
    if line.strip():
        msg = json.loads(line)
        by_id[str(msg.get("id"))] = msg
json.dump(by_id, open(sys.argv[2], "w"))
PY
}
BY_ID="$TMP/by_id.json"

call() {    # <id> <json of the call's params>
    printf '{"jsonrpc":"2.0","id":%s,"method":"tools/call","params":%s}\n' "$1" "$2"
}
search() {  # <id> <json of the arguments>
    call "$1" "{\"name\":\"tavily_search\",\"arguments\":$2}"
}
init='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
list='{"jsonrpc":"2.0","id":"L2","method":"tools/list"}'

# --------------------------------------------------------------- the main run
{
    echo "$init"
    echo '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    echo "$list"
    call 3 '{"name":"tavily_research","arguments":{"input":"x"}}'
    search 4 '{"query":"kubernetes","max_results":20,"search_depth":"advanced","include_images":true,"include_image_descriptions":true,"include_raw_content":true,"include_favicon":true,"time_range":"week"}'
    search 5 '{"query":"q","max_results":"10"}'
    search 6 '{"query":"q","max_results":2.0}'
    search 7 '{"query":"q"}'
    search 8 '{"query":"q","max_results":"many"}'
    search 9 '{"query":"q","max_results":0}'
    search 10 '{"query":"q","max_results":3}'
} > "$TMP/in"
run_proxy python3 "$FAKE" < "$TMP/in"

check "exit status 0 passed through" test "$rc" -eq 0
check "initialize answered by the server" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
sys.exit(0 if r["1"].get("result") == {} else 1)
PY

check "tools/list filtered to tavily_search" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
names = [t["name"] for t in r["L2"]["result"]["tools"]]
sys.exit(0 if names == ["tavily_search"] else 1)
PY

check "schema trimmed: dropped properties gone, max_results capped at 5" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
schema = r["L2"]["result"]["tools"][0]["inputSchema"]
props = schema["properties"]
dropped = {"include_images", "include_image_descriptions", "include_raw_content", "include_favicon", "search_depth"}
assert not dropped & set(props), sorted(dropped & set(props))
assert props["max_results"]["maximum"] == 5, props["max_results"]
assert {"query", "time_range", "topic", "include_domains"} <= set(props), sorted(props)
assert schema["required"] == ["query"], schema
PY

check "other tool refused: an error reply with the request's id" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
m = r["3"]
assert "error" in m and "result" not in m, m
assert m["error"]["code"] == -32601 and isinstance(m["error"]["message"], str), m
PY
check "other tool refused: the server never saw the call" test "$(grep -c 'tavily_research' "$FAKE_LOG")" -eq 0
check "notification forwarded to the server" grep -q '^notifications/initialized ' "$FAKE_LOG"

# The server echoes the arguments it received.
args_of() { python3 -c "import json,sys; r=json.load(open(sys.argv[1])); print(r[sys.argv[2]]['result']['content'][0]['text'])" "$BY_ID" "$1"; }
check "arguments clamped" python3 - "$(args_of 4)" <<'PY'
import json, sys
a = json.loads(sys.argv[1])
assert a == {"query": "kubernetes", "time_range": "week", "max_results": 5, "search_depth": "basic",
             "include_images": False, "include_image_descriptions": False,
             "include_raw_content": False, "include_favicon": False}, a
PY
max_of() { args_of "$1" | python3 -c "import json,sys; print(json.load(sys.stdin)['max_results'])"; }
check 'max_results "10" -> 5' test "$(max_of 5)" = 5
check "max_results 2.0 -> 2" test "$(max_of 6)" = 2
check "max_results absent -> 5" test "$(max_of 7)" = 5
check 'max_results "many" -> 5' test "$(max_of 8)" = 5
check "max_results 0 -> 1" test "$(max_of 9)" = 1
check "max_results 3 stays 3" test "$(max_of 10)" = 3

# ------------------------------------------------------------------- the key
check "key passed to the server in its environment" test "$(cat "$FAKE_KEY_OUT")" = "$KEY"
check "key in neither stdout nor stderr" test "$(cat "$TMP/out" "$TMP/err" | grep -c -F "$KEY")" -eq 0

printf 'abc\r\n' > "$TMP/key"
run_proxy python3 "$FAKE" <<< "$init"
check "key whitespace stripped" python3 - "$FAKE_KEY_OUT" <<'PY'
import sys
sys.exit(0 if open(sys.argv[1], newline="").read() == "abc" else 1)
PY

printf '%s\n' "$KEY" > "$TMP/key"
TAVILY_API_KEY=from-the-shell run_proxy python3 "$FAKE" <<< "$init"
check "the key file wins over TAVILY_API_KEY of the shell" test "$(cat "$FAKE_KEY_OUT")" = "$KEY"

TAVILY_SEARCH_KEY_FILE="$TMP/nokey" run_proxy python3 "$FAKE" <<< "$init"
check "missing key: exit 2" test "$rc" -eq 2
check "missing key: stderr names the file" grep -q -F "$TMP/nokey" "$TMP/err"
check "missing key: the server was never started" test ! -e "$FAKE_LOG" -a ! -e "$FAKE_KEY_OUT"
: > "$TMP/emptykey"
printf ' \n' > "$TMP/blankkey"
TAVILY_SEARCH_KEY_FILE="$TMP/emptykey" run_proxy python3 "$FAKE" <<< "$init"
check "empty key file: exit 2, the server never started" test "$rc" -eq 2 -a ! -e "$FAKE_LOG"
TAVILY_SEARCH_KEY_FILE="$TMP/blankkey" run_proxy python3 "$FAKE" <<< "$init"
check "blank key file: exit 2, the server never started" test "$rc" -eq 2 -a ! -e "$FAKE_LOG"

# ------------------------------------------------------------ the server side
run_proxy /nonexistent/npx -y tavily-mcp@0 <<< "$init"
check "missing npx: exit 127" test "$rc" -eq 127
check "missing npx: one line on stderr" test "$(wc -l < "$TMP/err")" -eq 1
check "missing npx: the line names the command" grep -q 'nonexistent/npx' "$TMP/err"

FAKE_TOOL_NAME=tavily-search run_proxy python3 "$FAKE" <<< "$list"
check "renamed tool: one warning naming tavily_search" test "$(grep -c 'tavily_search.*not offered' "$TMP/err")" -eq 1
check "renamed tool: the reply is still sent, with no tools" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
sys.exit(0 if r["L2"]["result"]["tools"] == [] else 1)
PY
run_proxy python3 "$FAKE" <<< "$list"
check "no warning when the tool is there" test ! -s "$TMP/err"

# Messages the proxy was not written for: one of them must not stop the session.
{
    echo '{"jsonrpc":"2.0","id":11,"method":"tools/call","params":["x"]}'
    echo '{"jsonrpc":"2.0","id":12,"method":"tools/list","params":["x"]}'
    echo 'this is not json'
    echo '[1,2]'
    echo '{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"tavily_search","arguments":["x"]}}'
    echo '{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"tavily_search"}}'
    echo '{"jsonrpc":"2.0","id":15,"method":"tools/call"}'
    echo "$list"
    search 16 '{"query":"still alive","max_results":9}'
} > "$TMP/in"
run_proxy python3 "$FAKE" < "$TMP/in"
check "malformed messages: exit 0, the proxy never stopped" test "$rc" -eq 0
check "malformed messages: tools/list answered after them" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert [t["name"] for t in r["L2"]["result"]["tools"]] == ["tavily_search"]
assert [t["name"] for t in r["12"]["result"]["tools"]] == ["tavily_search"]
a = json.loads(r["16"]["result"]["content"][0]["text"])
assert a["max_results"] == 5 and a["query"] == "still alive", a
PY
check "malformed messages: array params passed on to the server" grep -q ' 11$' "$FAKE_LOG"

FAKE_EXIT=3 run_proxy python3 "$FAKE" <<< "$init"
check "server exit status passed through (3)" test "$rc" -eq 3

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
