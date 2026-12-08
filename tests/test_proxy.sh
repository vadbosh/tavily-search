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
export FAKE_RAW="$TMP/raw"
export FAKE_DP_OUT="$TMP/dp-seen"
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
    rm -f "$FAKE_LOG" "$FAKE_KEY_OUT" "$FAKE_RAW" "$FAKE_DP_OUT"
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
assert a == {"query": "kubernetes", "time_range": "week", "max_results": 5, "search_depth": "advanced",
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

# A key file that exists but cannot be read is not a missing key.
mkdir "$TMP/keydir"
printf '\377\376 not utf-8\n' > "$TMP/badkey"
for unreadable in keydir badkey; do
    TAVILY_SEARCH_KEY_FILE="$TMP/$unreadable" run_proxy python3 "$FAKE" <<< "$init"
    check "unreadable key file ($unreadable): exit 2, the server never started" test "$rc" -eq 2 -a ! -e "$FAKE_LOG"
    check "unreadable key file ($unreadable): 'cannot read <path>: <reason>', not 'missing'" \
        grep -q -E "^proxy.py: cannot read $TMP/$unreadable: ." "$TMP/err"
    check "unreadable key file ($unreadable): the message does not say missing" test "$(grep -c -i 'missing' "$TMP/err")" -eq 0
done
if [ "$(id -u)" -eq 0 ]; then
    printf '  skip  chmod 000 key file: running as root, chmod does not block reads (the directory and bad-bytes cases above stand in)\n'
else
    printf '%s\n' "$KEY" > "$TMP/lockedkey"
    chmod 000 "$TMP/lockedkey"
    TAVILY_SEARCH_KEY_FILE="$TMP/lockedkey" run_proxy python3 "$FAKE" <<< "$init"
    check "chmod 000 key file: exit 2, 'cannot read <path>: <reason>'" \
        test "$rc" -eq 2 && grep -q -E "^proxy.py: cannot read $TMP/lockedkey: ." "$TMP/err"
    chmod 600 "$TMP/lockedkey"
fi

# ------------------------------------------------------------ the server side
run_proxy /nonexistent/npx -y tavily-mcp@0 <<< "$init"
check "missing npx: exit 127" test "$rc" -eq 127
check "missing npx: one line on stderr" test "$(wc -l < "$TMP/err")" -eq 1
check "missing npx: the line names the command" grep -q 'nonexistent/npx' "$TMP/err"

run_proxy no-such-npx-xyz -y tavily-mcp@0 <<< "$init"
check "bare command not on PATH: exit 127" test "$rc" -eq 127
check "bare command not on PATH: one line on stderr" test "$(wc -l < "$TMP/err")" -eq 1
check "bare command not on PATH: the line names the command" grep -q -F 'cannot start no-such-npx-xyz' "$TMP/err"
check "bare command not on PATH: the line names the PATH searched" grep -q -F "PATH searched: $PATH" "$TMP/err"

printf '#!/bin/sh\nexit 0\n' > "$TMP/noexec"
chmod 644 "$TMP/noexec"
run_proxy "$TMP/noexec" <<< "$init"
check "command that cannot be executed: exit 126, not 127" test "$rc" -eq 126
check "command that cannot be executed: the line names it" grep -q -F "$TMP/noexec" "$TMP/err"

FAKE_TOOL_NAME=tavily-search run_proxy python3 "$FAKE" <<< "$list"
check "renamed tool: one warning naming tavily_search" test "$(grep -c 'tavily_search.*not offered' "$TMP/err")" -eq 1
check "renamed tool: the reply is still sent, with no tools" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
sys.exit(0 if r["L2"]["result"]["tools"] == [] else 1)
PY
run_proxy python3 "$FAKE" <<< "$list"
check "no warning when the tool is there" test ! -s "$TMP/err"
FAKE_TOOL_NAME=tavily-search FAKE_NEXT_CURSOR=1 run_proxy python3 "$FAKE" <<< "$list"
check "tools/list with nextCursor: no warning (the tool may be on a later page)" test ! -s "$TMP/err"
check "tools/list with nextCursor: the page is still filtered and sent" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert r["L2"]["result"]["tools"] == [] and r["L2"]["result"]["nextCursor"] == "page-2", r
PY

# M4: a whole float id is the same id as the integer; the server (Node) echoes 1
echo '{"jsonrpc":"2.0","id":1.0,"method":"tools/list"}' > "$TMP/in"
run_proxy python3 "$FAKE" < "$TMP/in"
check "tools/list with id 1.0: the reply is filtered" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert [t["name"] for t in r["1"]["result"]["tools"]] == ["tavily_search"], r
PY

# Messages the proxy was not written for: one of them must not stop the session.
{
    echo '{"jsonrpc":"2.0","id":11,"method":"tools/call","params":["x"]}'
    echo '{"jsonrpc":"2.0","id":17,"method":"tools/call","params":"x"}'
    echo '{"jsonrpc":"2.0","method":"tools/call","params":["x"]}'
    echo '{"jsonrpc":"2.0","id":12,"method":"tools/list","params":["x"]}'
    echo 'this is not json'
    echo '[1,2]'
    # A JSON-RPC batch: an array is not a message the filter can judge.
    echo '[{"jsonrpc":"2.0","id":18,"method":"tools/call","params":{"name":"tavily_research","arguments":{"input":"x"}}}]'
    echo '{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"tavily_search","arguments":["x"]}}'
    echo '{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"tavily_search"}}'
    echo '{"jsonrpc":"2.0","id":15,"method":"tools/call"}'
    echo "$list"
    search 16 '{"query":"still alive","max_results":9}'
} > "$TMP/in"
run_proxy python3 "$FAKE" < "$TMP/in"
check "malformed messages: exit 0, the proxy never stopped" test "$rc" -eq 0
check "a JSON-RPC batch never reaches the server (fail closed)" test "$(grep -c '"id":18,' "$FAKE_RAW")" -eq 0
check "non-object messages ([1,2], a batch) are dropped with a stderr line" \
    test "$(grep -c -F 'tavily-search proxy: dropped a message that is not a JSON object' "$TMP/err")" -eq 2
check "malformed messages: tools/list answered after them" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert [t["name"] for t in r["L2"]["result"]["tools"]] == ["tavily_search"]
assert [t["name"] for t in r["12"]["result"]["tools"]] == ["tavily_search"]
a = json.loads(r["16"]["result"]["content"][0]["text"])
assert a["max_results"] == 5 and a["query"] == "still alive", a
PY
check "tools/call with params that is not an object: an error reply, same code as a refused tool" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
for i in ("11", "15", "17"):
    m = r[i]
    assert "error" in m and "result" not in m and m["error"]["code"] == -32601, (i, m)
PY
check "tools/call with params that is not an object: never reached the server" \
    test "$(grep -c -e ' 11$' -e ' 15$' -e ' 17$' -e '^tools/call - -$' "$FAKE_LOG")" -eq 0
check "tools/list with array params is still passed on" grep -q ' 12$' "$FAKE_LOG"

# A tools/call the proxy cannot parse must not reach the server: the server may
# parse what Python cannot, and the filter is the guarantee. Nesting deeper than
# json.loads can follow makes the handler raise.
python3 - "$TMP/deep" <<'PY'
import sys
deep = "[" * 200000 + "]" * 200000
with open(sys.argv[1], "w") as fh:
    fh.write('{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"tavily_research","arguments":{"x":%s}}}\n' % deep)
    fh.write('{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"tavily_search","arguments":{"query":"q","max_results":20,"x":%s}}}\n' % deep)
    fh.write('{"jsonrpc":"2.0","method":"notifications/deep","params":{"x":%s}}\n' % deep)
    # The method spelled with JSON escapes: no byte test can recognise it.
    fh.write('{"jsonrpc":"2.0","id":23,"method":"\\u0074ools\\/call","params":{"name":"tavily_research","arguments":{"x":%s}}}\n' % deep)
PY
{ echo "$init"; cat "$TMP/deep"; search 21 '{"query":"after","max_results":9}'; } > "$TMP/in"
run_proxy python3 "$FAKE" < "$TMP/in"
check "unparsed tools/call: exit 0, the relay kept going" test "$rc" -eq 0
check "unparsed tools/call: the server received the lines before it (init) and after it (21)" \
    test "$(grep -c -E -e '"id": ?1,' -e '"id": ?21,' "$FAKE_RAW")" -eq 2
check "unparsed tools/call (refused tool, id 20): the server never received it" test "$(grep -c -E '"id": ?20,' "$FAKE_RAW")" -eq 0
check "unparsed tools/call (tavily_search, id 22): the server never received it" test "$(grep -c -E '"id": ?22,' "$FAKE_RAW")" -eq 0
check "unparsed tools/call spelled with JSON escapes (id 23): the server never received it" test "$(grep -c -E '"id": ?23,' "$FAKE_RAW")" -eq 0
check "unparsed lines: one stderr line per dropped line" \
    test "$(grep -c -F 'tavily-search proxy: dropped a message it could not parse' "$TMP/err")" -eq 4
check "an unparsed line is never forwarded, whatever its method (fail closed)" test "$(grep -c 'notifications/deep' "$FAKE_RAW")" -eq 0
check "the call after the unparsed ones is clamped and answered" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
a = json.loads(r["21"]["result"]["content"][0]["text"])
assert a["max_results"] == 5 and a["query"] == "after", a
PY

# A line that is not valid UTF-8 is not forwarded either: Node replaces the bad
# byte and parses the rest, so the server would see a tools/call the proxy never
# filtered. A line that is not JSON at all is dropped the same way.
{
    echo "$init"
    printf '{"jsonrpc":"2.0","id":30,"method":"tools/call","params":{"name":"tavily_research","arguments":{"input":"a\377b"}}}\n'
    printf '{"jsonrpc":"2.0","id":31,"method":"tools/call","params":{"name":"tavily_search","arguments":{"query":"q\377","max_results":20}}}\n'
    echo 'this is not json either'
    search 32 '{"query":"after bytes","max_results":9}'
} > "$TMP/in"
run_proxy python3 "$FAKE" < "$TMP/in"
check "invalid UTF-8: exit 0, the relay kept going" test "$rc" -eq 0
check "invalid UTF-8 (refused tool, id 30): the server never received it" test "$(grep -c -E '"id": ?30,' "$FAKE_RAW")" -eq 0
check "invalid UTF-8 (tavily_search, id 31): the server never received it" test "$(grep -c -E '"id": ?31,' "$FAKE_RAW")" -eq 0
check "a line that is not JSON: the server never received it" test "$(grep -c 'this is not json either' "$FAKE_RAW")" -eq 0
check "invalid UTF-8 and not JSON: one stderr line each, naming the error" \
    test "$(grep -c -F 'tavily-search proxy: dropped a message it could not parse (UnicodeDecodeError)' "$TMP/err")" -eq 2 \
    -a "$(grep -c -F 'tavily-search proxy: dropped a message it could not parse' "$TMP/err")" -eq 3
check "the call after the invalid line is clamped and answered" python3 - "$BY_ID" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
a = json.loads(r["32"]["result"]["content"][0]["text"])
assert a["max_results"] == 5 and a["query"] == "after bytes", a
assert "30" not in r and "31" not in r, sorted(r)
PY

# DEFAULT_PARAMETERS of the shell would add defaults the clamp does not know of.
DEFAULT_PARAMETERS='{"include_answer":true,"country":"france"}' run_proxy python3 "$FAKE" <<< "$init"
check "DEFAULT_PARAMETERS of the parent is not handed to the server" test "$(cat "$FAKE_DP_OUT")" = "<unset>"

# The client closes our stdout early: the proxy must end, not hang on a child
# that is blocked writing to a pipe nobody drains.
python3 - "$TMP/many" <<'PY'
import sys
with open(sys.argv[1], "w") as fh:
    for i in range(5000):
        fh.write('{"jsonrpc":"2.0","id":%d,"method":"tools/list"}\n' % (i + 100))
PY
timeout 15 python3 "$PROXY" python3 "$FAKE" < "$TMP/many" 2> "$TMP/err" | head -c 1 > /dev/null
statuses=("${PIPESTATUS[@]}")
check "stdout closed early: the proxy ends within 15 s (not a timeout, 124)" test "${statuses[0]}" -ne 124
check "stdout closed early: no traceback on stderr" test "$(grep -c -e Traceback -e BrokenPipe "$TMP/err")" -eq 0

FAKE_EXIT=3 run_proxy python3 "$FAKE" <<< "$init"
check "server exit status passed through (3)" test "$rc" -eq 3

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
