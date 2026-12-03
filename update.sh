#!/usr/bin/env bash
# Move the pinned tavily-mcp to a newer upstream version.
#
#   ./update.sh               the newest version on npm
#   ./update.sh 0.2.23        that version
#   ./update.sh --no-live     skip the real search (it costs one Tavily credit)
#
# Steps: refuse on a dirty working tree; refuse a version npm does not have
# (`npm view tavily-mcp@<v> version`); set VERSION in lib/wire.py; run the
# offline suites tests/test_proxy.sh and tests/test_install.sh (not
# tests/test_update.sh: it runs this script); unless --no-live, run
# tests/live_probe.py --check-schema on the new version — it reads the real
# tools/list of the unfiltered server and fails when tavily_search no longer
# has a property the proxy removes or caps (the clamp would silently stop
# applying), then makes one real search through the proxy; add the change to
# `## Unreleased` in CHANGELOG.md. Any failure puts the old pin back.
#
# It does not commit, tag or install: review the diff, then release (/release
# or ./release.sh), then ./install.sh on each machine.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SRC"
WANT=""
LIVE=1
while [ $# -gt 0 ]; do
    case "$1" in
        --no-live)   LIVE=0 ;;
        -h|--help)   awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
        -*)          echo "unknown option: $1" >&2; exit 2 ;;
        *)           WANT="$1" ;;
    esac
    shift
done

pinned="$(sed -n 's/^VERSION = "\(.*\)"$/\1/p' lib/wire.py)"
[ -n "$pinned" ] || { echo "no VERSION line in lib/wire.py" >&2; exit 1; }
if [ -z "$WANT" ]; then
    WANT="$(python3 lib/upstream.py --latest)" || { echo "npm unreadable, or its latest is a pre-release: name a version" >&2; exit 1; }
fi
echo "pinned $pinned, target $WANT"
if [ "$WANT" = "$pinned" ]; then echo "already at $pinned — nothing to do"; exit 0; fi

if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    echo "working tree has uncommitted changes — commit or stash them first" >&2; exit 1
fi
if ! python3 lib/upstream.py --exists "$WANT"; then
    echo "npm has no tavily-mcp@$WANT (or cannot be asked) — not updating" >&2
    exit 1
fi

# From here on, anything that does not end in `done=1` puts the pin back: a
# failed suite, a failed probe, a missing CHANGELOG.md, an interrupt.
backup="$(mktemp)"
cp lib/wire.py "$backup"
done=0
finish() {
    if [ "$done" -ne 1 ]; then cp "$backup" lib/wire.py; echo "pin restored to $pinned" >&2; fi
    rm -f "$backup" lib/wire.py.tmp
}
trap finish EXIT
trap 'exit 130' INT TERM

sed -i.tmp "s/^VERSION = \"$pinned\"$/VERSION = \"$WANT\"/" lib/wire.py
if ! grep -q "^VERSION = \"$WANT\"$" lib/wire.py; then echo "could not set VERSION" >&2; exit 1; fi
echo "pin $pinned → $WANT (lib/wire.py)"

bash tests/test_proxy.sh -q
bash tests/test_install.sh -q
if [ "$LIVE" -eq 1 ]; then
    python3 tests/live_probe.py --check-schema --package "tavily-mcp@$WANT"
fi

note="- Server: tavily-mcp $pinned → $WANT ([npm](https://www.npmjs.com/package/tavily-mcp/v/$WANT))."
python3 - "$note" <<'PY'
import sys
note = sys.argv[1]
text = open("CHANGELOG.md", encoding="utf-8").read()
if "\n## Unreleased\n\n" in text:
    # First item of the existing section.
    text = text.replace("\n## Unreleased\n\n", "\n## Unreleased\n\n" + note + "\n", 1)
else:
    # A new section above the newest release.
    at = text.index("\n## ")
    text = text[:at] + "\n## Unreleased\n\n" + note + "\n" + text[at:]
open("CHANGELOG.md", "w", encoding="utf-8").write(text)
PY
done=1
echo "CHANGELOG.md: $note"
echo "next: review git diff, commit, release (/release), then ./install.sh"
