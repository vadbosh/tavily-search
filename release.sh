#!/usr/bin/env bash
# release.sh — keep the changelog, the tag and the installed copies in agreement.
#
#   ./release.sh check     say whether they agree; exit 3 if they do not
#   ./release.sh tag       create the missing annotated tag for the current version
#
# The newest numbered heading in CHANGELOG.md (`## 0.1.0 — 2026-12-03`) is the
# version of this repository. The server version is VERSION in lib/wire.py. A
# release is: rename `## Unreleased` to the number and date, commit,
# `./release.sh tag`, push with --follow-tags, ./install.sh. `check` says which
# of those steps is missing, including the last one: an installed copy or a
# server entry that is behind is the one that runs. It also reports whether the
# API key file is there with mode 0600 (never its content).
set -uo pipefail

tilde() { case "$1" in "$HOME"*) printf '~%s' "${1#"$HOME"}" ;; *) printf '%s' "$1" ;; esac; }

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SRC" || exit 2
RULE="tavily-search.md"

version() {
    sed -n 's/^## \([0-9][0-9.]*\) — .*/\1/p' CHANGELOG.md 2>/dev/null | head -1
}

installed() {
    local proxy
    cat <<LIST
rules/$RULE $HOME/.claude/rules/$RULE
rules/$RULE $HOME/.codex/memories/$RULE
rules/$RULE $HOME/.config/opencode/instructions/$RULE
LIST
    # An empty path would be skipped as "not installed", and nothing would say so.
    proxy="$(python3 lib/wire.py proxy)" || return 1
    echo "lib/proxy.py $proxy"
}

check() {
    local v bad=0 n=0 stale=0 ide rc key list
    v="$(version)"
    if [ -z "$v" ]; then
        # Before the first release the rest of the check is still worth having.
        echo "  version:      none — no '## X.Y.Z — date' heading in CHANGELOG.md"; bad=1
    else
        echo "  version:      $v (CHANGELOG.md), server $(python3 lib/wire.py package)"
        if git rev-parse -q --verify "refs/tags/v$v" >/dev/null; then
            echo "  git tag:      v$v exists"
            local since
            since="$(git rev-list --count "v$v..HEAD")"
            if [ "$since" -eq 0 ]; then
                echo "  unreleased:   nothing since v$v"
            else
                echo "  unreleased:   $since commit(s) since v$v"
                grep -q '^## Unreleased' CHANGELOG.md || { echo "                and no '## Unreleased' section describes them"; bad=1; }
            fi
        else
            echo "  git tag:      v$v MISSING — ./release.sh tag"; bad=1
        fi
    fi
    [ -z "$(git status --porcelain)" ] || { echo "  working tree: uncommitted changes"; bad=1; }
    list="$(installed)" || { echo "  installed:    cannot tell where the proxy is installed — python3 lib/wire.py proxy failed"; stale=1; }
    while read -r src dst; do
        [ -e "$dst" ] || continue
        n=$((n + 1))
        if ! cmp -s "$src" "$dst"; then echo "  installed:    $(tilde "$dst") differs from $src — ./install.sh"; stale=1; fi
    done <<< "$list"
    if [ "$n" -eq 0 ]; then
        echo "  installed:    nothing installed — ./install.sh"
    elif [ "$stale" -eq 0 ]; then
        echo "  installed:    $n cop(ies), all identical to this checkout"
    fi
    for ide in claude codex opencode; do
        python3 lib/wire.py "$ide" --check >/dev/null 2>&1; rc=$?
        case "$rc" in
            0) echo "  server entry: $ide current" ;;
            3) ;;
            4) echo "  server entry: $ide behind this checkout — ./install.sh"; stale=1 ;;
            *) echo "  server entry: $ide unreadable — python3 lib/wire.py $ide --check"; stale=1 ;;
        esac
    done
    [ "$stale" -eq 0 ] || bad=1
    # Presence and mode only: key-status never prints what the file holds.
    key="$(python3 lib/wire.py key-status 2>&1)"; rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "  key file:     $key"
    else
        echo "  key file:     $key — expected present 0600 ($(tilde "$(python3 lib/wire.py keyfile)"))"; bad=1
    fi
    # Information only: a newer upstream is not a defect of this release, and
    # an unreachable npm must not fail a check made offline.
    echo "  $(python3 lib/upstream.py 2>&1 | tail -1)"
    if [ "$bad" -eq 0 ]; then echo "  everything agrees on $v"; return 0; fi
    return 3
}

make_tag() {
    local v
    v="$(version)"
    [ -n "$v" ] || { echo "no version in CHANGELOG.md" >&2; return 2; }
    if git rev-parse -q --verify "refs/tags/v$v" >/dev/null; then echo "v$v already exists"; return 0; fi
    [ -z "$(git status --porcelain)" ] || { echo "commit first: the tag must point at what CHANGELOG.md describes" >&2; return 2; }
    git tag -a "v$v" -m "tavily-search $v"
    echo "created v$v at $(git rev-parse --short HEAD)"
    echo "push it with:  git push --follow-tags"
}

case "${1:-check}" in
    check) check ;;
    tag)   make_tag ;;
    *)     sed -n '2,13p' "$0" | sed -e 's/^# //' -e 's/^#$//'; exit 2 ;;
esac
