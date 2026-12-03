#!/usr/bin/env bash
# tests/test_update.sh — lib/upstream.py, update.sh, release.sh and live_probe.py.
#
#   bash tests/test_update.sh       every case, then a summary
#   bash tests/test_update.sh -q    failures and the summary only
#
# npm is replaced by a stub on PATH: it knows the versions listed in
# $TMP/npm-versions and answers `npm view tavily-mcp[@V] version` from them. No
# network, no real npx, no Tavily credit. update.sh runs on a copy of this
# checkout in a temporary git repository, never on the checkout itself; the copy
# gets its own CHANGELOG.md, and its offline suites are replaced by stubs that
# record they ran (the real ones take minutes). update.sh never runs the real
# tests/live_probe.py here: its copy gets a stub in its place. live_probe.py is
# run on its own against a stub `npx` on PATH (tests/fake_tavily.py, or a server
# that hangs): never the real npx, never Tavily.
set -uo pipefail

SRC="$(cd "$(dirname "$0")/.." && pwd)"
QUIET=0
[ "${1:-}" = "-q" ] && QUIET=1
TMP="$(mktemp -d)"
trap 'rm -r "$TMP"' EXIT
export PYTHONDONTWRITEBYTECODE=1
unset TAVILY_SEARCH_KEY_FILE

pass=0
fail=0
ok() { pass=$((pass + 1)); [ "$QUIET" -eq 1 ] || printf '  ok    %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL  %s — %s\n' "$1" "$2"; }
check() {
    local name="$1"; shift
    if "$@" >"$TMP/chk" 2>&1; then ok "$name"; else no "$name" "$(head -3 "$TMP/chk")"; fi
}

PINNED="$(sed -n 's/^VERSION = "\(.*\)"$/\1/p' "$SRC/lib/wire.py")"
NEXT="99.0.0"

# The npm stub. $TMP/npm-latest is what `npm view tavily-mcp version` prints;
# $TMP/npm-versions lists the versions `npm view tavily-mcp@V version` knows.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/npm" <<EOF
#!/bin/sh
[ "\$1" = view ] || exit 2
[ "\$3" = version ] || exit 2
[ -e "$TMP/npm-down" ] && { echo "npm ERR! network" >&2; exit 1; }
case "\$2" in
    tavily-mcp) cat "$TMP/npm-latest" ;;
    tavily-mcp@*)
        v="\${2#tavily-mcp@}"
        if grep -qx "\$v" "$TMP/npm-versions"; then echo "\$v"; else echo "npm ERR! code E404" >&2; exit 1; fi ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$TMP/bin/npm"
export PATH="$TMP/bin:$PATH"
printf '%s\n' "$NEXT" > "$TMP/npm-latest"
printf '%s\n%s\n' "$PINNED" "$NEXT" > "$TMP/npm-versions"

# ---------------------------------------------------------------- upstream.py
python3 "$SRC/lib/upstream.py" > "$TMP/out"; rc=$?
check "upstream: a newer version exits 10" test "$rc" -eq 10
check "upstream: names it and the next step" rg -q -F "upstream:     $NEXT on npm, pinned $PINNED — ./update.sh" "$TMP/out"
check "upstream: --latest prints the newest" test "$(python3 "$SRC/lib/upstream.py" --latest)" = "$NEXT"
check "upstream: --exists, a version npm has — exit 0" python3 "$SRC/lib/upstream.py" --exists "$NEXT"
python3 "$SRC/lib/upstream.py" --exists 98.1.1 > "$TMP/out" 2>&1; rc=$?
check "upstream: --exists, a version npm lacks — exit 1" test "$rc" -eq 1

printf '%s\n' "$PINNED" > "$TMP/npm-latest"
python3 "$SRC/lib/upstream.py" > "$TMP/out"; rc=$?
check "upstream: pinned is newest — exit 0" test "$rc" -eq 0
check "upstream: says so" rg -q -F "upstream:     $PINNED is the newest on npm" "$TMP/out"

printf '1.0.0-rc.1\n' > "$TMP/npm-latest"
python3 "$SRC/lib/upstream.py" > "$TMP/out"; rc=$?
check "upstream: a pre-release is not newer than the pin" test "$rc" -eq 0
python3 "$SRC/lib/upstream.py" --latest > "$TMP/out" 2>&1; rc=$?
check "upstream: --latest refuses a pre-release" test "$rc" -ne 0

touch "$TMP/npm-down"
python3 "$SRC/lib/upstream.py" > "$TMP/out"; rc=$?
check "upstream: npm unreachable — exit 2" test "$rc" -eq 2
check "upstream: says it was not checked" rg -q "not checked" "$TMP/out"
python3 "$SRC/lib/upstream.py" --exists "$NEXT" > "$TMP/out" 2>&1; rc=$?
check "upstream: --exists with npm unreachable — not 0" test "$rc" -ne 0
rm "$TMP/npm-down"

PY3="$(command -v python3)"
PATH="/nonexistent" "$PY3" "$SRC/lib/upstream.py" > "$TMP/out"; rc=$?
check "upstream: no npm at all — exit 2" test "$rc" -eq 2
check "upstream: ... and says it was not checked" rg -q "not checked" "$TMP/out"

printf '%s\n' "$NEXT" > "$TMP/npm-latest"

# ---------------------------------------------------------------- update.sh on a copy
CHANGELOG_PLAIN='# Changelog

## 0.1.0 — 2026-12-03

- First release.
'
# The same section as the plain one, in the shapes `## Unreleased` can take.
CHANGELOG_DIRECT='# Changelog

## Unreleased
- Something already here.

## 0.1.0 — 2026-12-03

- First release.
'
CHANGELOG_FIRST='## Unreleased

- Something already here.

## 0.1.0 — 2026-12-03

- First release.
'
CHANGELOG_CRLF=$'# Changelog\r\n\r\n## Unreleased\r\n\r\n- Something already here.\r\n\r\n## 0.1.0 — 2026-12-03\r\n\r\n- First release.\r\n'
CHANGELOG_UNRELEASED='# Changelog

## Unreleased

- Something already here.

## 0.1.0 — 2026-12-03

- First release.
'
# copy NAME [CHANGELOG-TEXT] — a git repository with the checkout, a CHANGELOG
# and stubbed suites. R is the copy.
copy() {
    R="$TMP/repo-$1"
    mkdir -p "$R" && (cd "$SRC" && tar cf - --exclude=.git --exclude=.superpowers .) | (cd "$R" && tar xf -)
    printf '%s' "${2-$CHANGELOG_PLAIN}" > "$R/CHANGELOG.md"
    [ -n "${2-x}" ] || rm "$R/CHANGELOG.md"
    for t in test_proxy test_install; do
        printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/ran-%s"\nexit 0\n' "$t" "$TMP" "$1" > "$R/tests/$t.sh"
    done
    # Running it would recurse into this very suite.
    printf '#!/usr/bin/env bash\ntouch "%s/ran-test_update-%s"\nexit 1\n' "$TMP" "$1" > "$R/tests/test_update.sh"
    printf '#!/usr/bin/env python3\nimport sys\nopen("%s/live-%s", "a").write(" ".join(sys.argv[1:]) + "\\n")\nsys.exit(0)\n' "$TMP" "$1" > "$R/tests/live_probe.py"
    [ -z "${NOGIT:-}" ] || return 0
    (cd "$R" && git init -q && git add -A && git -c user.email=t@t -c user.name=t commit -qm init)
}
pinned_in() { sed -n 's/^VERSION = "\(.*\)"$/\1/p' "$1/lib/wire.py"; }
upd() { # upd NAME ARGS… — run update.sh of copy NAME, output in $TMP/out, status in rc
    local n="$1"; shift
    bash "$TMP/repo-$n/update.sh" "$@" > "$TMP/out" 2>&1; rc=$?
}
unreleased() { # the text of the Unreleased section of $1/CHANGELOG.md
    python3 - "$1/CHANGELOG.md" <<'PY'
import sys
t = open(sys.argv[1]).read()
u = t.index("## Unreleased")
n = t.find("\n## ", u + 1)
print(t[u:n if n >= 0 else len(t)])
PY
}

copy ok "$CHANGELOG_UNRELEASED"
upd ok --no-live
check "update: newer version — exit 0" test "$rc" -eq 0
check "update: pin moved" test "$(pinned_in "$R")" = "$NEXT"
check "update: CHANGELOG gets the change first under Unreleased" test "$(unreleased "$R" | sed -n 3p)" = "- Server: tavily-mcp $PINNED → $NEXT ([npm](https://www.npmjs.com/package/tavily-mcp/v/$NEXT))."
check "update: CHANGELOG keeps the line already there" rg -q -F -- "- Something already here." "$R/CHANGELOG.md"
check "update: ran the proxy suite, quiet" rg -q -x "test_proxy -q" "$TMP/ran-ok"
check "update: ran the install suite, quiet" rg -q -x "test_install -q" "$TMP/ran-ok"
check "update: never ran its own suite (it would recurse)" test ! -e "$TMP/ran-test_update-ok"
check "update: --no-live — no live probe" test ! -e "$TMP/live-ok"
check "update: says what to do next" rg -q "next: review git diff" "$TMP/out"
check "update: leaves nothing but the two files changed" test "$(cd "$R" && git status --porcelain | sed 's/^ M //' | sort | tr '\n' ' ')" = "CHANGELOG.md lib/wire.py "

copy fresh "$CHANGELOG_PLAIN"
upd fresh --no-live
check "update: no Unreleased section — a new one above the newest release" test "$rc" -eq 0 \
    -a "$(rg -n -x '## (Unreleased|0\.1\.0 — 2026-12-03)' "$R/CHANGELOG.md" | cut -d: -f2- | tr '\n' '|')" = "## Unreleased|## 0.1.0 — 2026-12-03|"
check "update: ... and the line sits in it" rg -q -F -- "- Server: tavily-mcp $PINNED → $NEXT" "$R/CHANGELOG.md"

copy given "$CHANGELOG_PLAIN"
upd given "$NEXT" --no-live
check "update: version given as an argument" test "$rc" -eq 0 -a "$(pinned_in "$R")" = "$NEXT"

copy live "$CHANGELOG_PLAIN"
upd live
check "update: with the live step — exit 0" test "$rc" -eq 0 -a "$(pinned_in "$R")" = "$NEXT"
check "update: live probe asked for the schema check on the new package" rg -q -x -- "--check-schema --package tavily-mcp@$NEXT" "$TMP/live-live"

copy livefail "$CHANGELOG_PLAIN"
printf '#!/usr/bin/env python3\nimport sys\nsys.exit(1)\n' > "$R/tests/live_probe.py"
(cd "$R" && git -c user.email=t@t -c user.name=t commit -qam "live probe fails")
upd livefail
check "update: live probe fails — exit non-zero" test "$rc" -ne 0
check "update: live probe fails — pin restored" test "$(pinned_in "$R")" = "$PINNED"
check "update: live probe fails — tree clean again" test -z "$(cd "$R" && git status --porcelain)"

copy same "$CHANGELOG_PLAIN"
printf '%s\n' "$PINNED" > "$TMP/npm-latest"
upd same --no-live
check "update: already newest — nothing to do, exit 0" test "$rc" -eq 0 -a "$(pinned_in "$R")" = "$PINNED"
check "update: ... and no suite ran" test ! -e "$TMP/ran-same"
printf '%s\n' "$NEXT" > "$TMP/npm-latest"

copy unknown "$CHANGELOG_PLAIN"
upd unknown 98.1.1 --no-live
check "update: version npm does not know — refused, pin kept" test "$rc" -ne 0 -a "$(pinned_in "$R")" = "$PINNED"
check "update: says why" rg -q "98.1.1" "$TMP/out"
check "update: ... and no suite ran" test ! -e "$TMP/ran-unknown"

copy dirty "$CHANGELOG_PLAIN"
echo "x" >> "$R/README.md"
upd dirty --no-live
check "update: dirty working tree — refused, pin kept" test "$rc" -ne 0 -a "$(pinned_in "$R")" = "$PINNED"
check "update: dirty working tree — says why" rg -q "uncommitted changes" "$TMP/out"
check "update: dirty working tree — no suite ran" test ! -e "$TMP/ran-dirty"

NOGIT=1 copy nogit "$CHANGELOG_PLAIN"
upd nogit --no-live
check "update: not a git work tree — refused, pin kept" test "$rc" -ne 0 -a "$(pinned_in "$R")" = "$PINNED"
check "update: not a git work tree — says so" rg -q -F "not a git work tree" "$TMP/out"
check "update: not a git work tree — no suite ran" test ! -e "$TMP/ran-nogit"

# `## Unreleased` in the shapes a hand-kept changelog has: one section, never two.
for variant in DIRECT FIRST CRLF; do
    case "$variant" in
        DIRECT) text="$CHANGELOG_DIRECT" ;;
        FIRST)  text="$CHANGELOG_FIRST" ;;
        CRLF)   text="$CHANGELOG_CRLF" ;;
    esac
    copy "var-$variant" "$text"
    upd "var-$variant" --no-live
    check "update: Unreleased $variant — exit 0, pin moved" test "$rc" -eq 0 -a "$(pinned_in "$R")" = "$NEXT"
    check "update: Unreleased $variant — still one Unreleased heading" test "$(rg -c '^## Unreleased' "$R/CHANGELOG.md")" = 1
    check "update: Unreleased $variant — the change sits in it" test -n "$(unreleased "$R" | rg -F -- "- Server: tavily-mcp $PINNED → $NEXT")"
    check "update: Unreleased $variant — the old line is kept" test -n "$(unreleased "$R" | rg -F -- '- Something already here.')"
done
check "update: Unreleased CRLF — the file stays CRLF throughout" python3 -I -c '
import sys
data = open(sys.argv[1], "rb").read()
sys.exit(0 if b"\n" not in data.replace(b"\r\n", b"") else 1)' "$TMP/repo-var-CRLF/CHANGELOG.md"

# Interrupted while the suites run: the pin and the CHANGELOG line go back
# together (both are written before the first suite). TERM, not INT: a shell
# started in the background ignores INT, and the script traps both the same way.
copy term "$CHANGELOG_PLAIN"
# The stub notes whether both files had already moved when the signal came.
# shellcheck disable=SC2016  # the $-expressions are for the stub, not for this shell
printf '#!/usr/bin/env bash\nrg -q -F "Server: tavily-mcp" CHANGELOG.md && touch "%s/term-both-moved"\nkill -TERM "$PPID"\nsleep 1\nexit 0\n' "$TMP" > "$R/tests/test_install.sh"
(cd "$R" && git -c user.email=t@t -c user.name=t commit -qam "suite signals update.sh")
upd term --no-live
check "update: interrupted — the CHANGELOG line and the pin had both moved" test -e "$TMP/term-both-moved"
check "update: interrupted — exit non-zero" test "$rc" -ne 0
check "update: interrupted — pin restored" test "$(pinned_in "$R")" = "$PINNED"
check "update: interrupted — CHANGELOG line gone with it" test "$(cat "$R/CHANGELOG.md")" = "$(printf '%s' "$CHANGELOG_PLAIN")"
check "update: interrupted — tree clean again" test -z "$(cd "$R" && git status --porcelain)"

copy failing "$CHANGELOG_PLAIN"
printf '#!/usr/bin/env bash\nexit 1\n' > "$R/tests/test_install.sh"
(cd "$R" && git -c user.email=t@t -c user.name=t commit -qam broken)
upd failing --no-live
check "update: failing suite — exit non-zero" test "$rc" -ne 0
check "update: failing suite — pin restored" test "$(pinned_in "$R")" = "$PINNED"
check "update: failing suite — tree clean again" test -z "$(cd "$R" && git status --porcelain)"
check "update: failing suite — CHANGELOG untouched" test "$(cat "$R/CHANGELOG.md")" = "$(printf '%s' "$CHANGELOG_PLAIN")"

copy nolog ""
upd nolog --no-live
check "update: no CHANGELOG.md — exit non-zero, pin restored" test "$rc" -ne 0 -a "$(pinned_in "$R")" = "$PINNED"

touch "$TMP/npm-down"
copy down "$CHANGELOG_PLAIN"
upd down --no-live
check "update: npm unreachable — exit non-zero, pin kept" test "$rc" -ne 0 -a "$(pinned_in "$R")" = "$PINNED"
rm "$TMP/npm-down"

# ---------------------------------------------------------------- release.sh
copy rel "$CHANGELOG_PLAIN"
mkdir -p "$TMP/home-empty"
relcheck() { (cd "$R" && HOME="$TMP/home-empty" XDG_CONFIG_HOME="$TMP/home-empty/.config" ./release.sh check) > "$TMP/out" 2>&1; rc=$?; }
relcheck
check "release: nothing installed — said so" rg -q -F "nothing installed" "$TMP/out"
check "release: nothing installed — not 'all identical'" test -z "$(rg -F 'all identical' "$TMP/out")"
sed 's/^        print(PROXY)$/        return 7/' "$R/lib/wire.py" > "$R/lib/wire.py.new" && mv "$R/lib/wire.py.new" "$R/lib/wire.py"
relcheck
check "release: wire.py cannot name the proxy path — said" rg -q -F "python3 lib/wire.py proxy" "$TMP/out"
check "release: wire.py cannot name the proxy path — the check fails" test "$rc" -eq 3

# Before the first numbered heading the rest of the check still runs.
copy nohead '# Changelog

## Unreleased

- First release.
'
relcheck
check "release: no numbered heading — the check fails" test "$rc" -eq 3
check "release: no numbered heading — says so" rg -q -F "version:      none" "$TMP/out"
check "release: no numbered heading — still reports the installed copies" rg -q -F "installed:" "$TMP/out"
check "release: no numbered heading — still reports the key file" rg -q "key file:" "$TMP/out"
check "release: no numbered heading — never says everything agrees" test -z "$(rg -F 'everything agrees' "$TMP/out")"

# ---------------------------------------------------------------- live_probe.py
# Stub `npx`es: one is the fake server; the other's server never answers and
# never exits (a grandchild that keeps the stdout pipe open, as npm exec does).
KEYF="$TMP/probe-key"
printf 'tvly-not-a-real-key\n' > "$KEYF"
mkdir -p "$TMP/npx-ok" "$TMP/npx-hang"
printf '#!/bin/sh\nexec python3 "%s/tests/fake_tavily.py"\n' "$SRC" > "$TMP/npx-ok/npx"
printf '#!/bin/sh\nsleep 40 &\nwait\n' > "$TMP/npx-hang/npx"
chmod +x "$TMP/npx-ok/npx" "$TMP/npx-hang/npx"
probe() { # probe STUBDIR CHECKOUT ARGS… — output in $TMP/out, status in rc, seconds in secs
    local stub="$1" co="$2" t0=$SECONDS
    shift 2
    TAVILY_SEARCH_KEY_FILE="$KEYF" PATH="$stub:$PATH" timeout 25 python3 -I "$co/tests/live_probe.py" "$@" > "$TMP/out" 2>&1; rc=$?
    secs=$((SECONDS - t0))
}
probe "$TMP/npx-ok" "$SRC" --check-schema --timeout 20 --query https://example.com/found
check "probe: against the fake server — exit 0" test "$rc" -eq 0
check "probe: ... and one url found" rg -q -F "1 url(s)" "$TMP/out"
check "probe: the key is not printed" test -z "$(rg -F 'tvly-not-a-real-key' "$TMP/out")"

# The proxy must offer max_results with its cap: a copy whose proxy forgets it.
mkdir -p "$TMP/probe-nomax"
cp -R "$SRC/lib" "$SRC/tests" "$TMP/probe-nomax/"
sed 's/^            props\["max_results"\]\["maximum"\] = MAX_RESULTS$/            pass/' "$SRC/lib/proxy.py" > "$TMP/probe-nomax/lib/proxy.py"
check "probe: the copy's proxy differs from the real one" test -n "$(cmp "$SRC/lib/proxy.py" "$TMP/probe-nomax/lib/proxy.py" 2>&1)"
probe "$TMP/npx-ok" "$TMP/probe-nomax" --check-schema --timeout 20 --query https://example.com/found
check "probe: proxy without the max_results cap — exit non-zero" test "$rc" -ne 0 -a "$rc" -ne 124
check "probe: ... and it names max_results" rg -q "max_results" "$TMP/out"

probe "$TMP/npx-hang" "$SRC" --check-schema --timeout 2
check "probe: a server that never answers — exit non-zero, not killed from outside" test "$rc" -ne 0 -a "$rc" -ne 124
check "probe: ... within its timeout, not the server's" test "$secs" -lt 15

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
