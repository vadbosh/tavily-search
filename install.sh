#!/usr/bin/env bash
# Install tavily-search — Linux / macOS.
#
#   ./install.sh                  install into every assistant found
#   ./install.sh --dry-run        print what would happen, change nothing
#   ./install.sh --ide NAME       only claude, codex or opencode
#   ./install.sh --no-rule        the MCP server only, no rule file
#
# What goes where:
#   the MCP server tavily          tavily-mcp, pinned, run by npx; fetched by npx
#                                  the first time an assistant starts it
#   ~/.local/share/tavily-search/proxy.py
#                                  sits between the assistant and the server:
#                                  one tool (tavily_search), arguments clamped,
#                                  the API key read from a file and handed to
#                                  the server, nowhere else
#   ~/.config/tavily-search/key    the API key, one file, mode 0600. Taken from
#                                  TAVILY_API_KEY or from a tavily entry that
#                                  held it (before the entries are rewritten);
#                                  asked for on a terminal; with neither the
#                                  script stops (exit 2) before writing anything
#   ~/.claude.json  ~/.claude/mcp.json  ~/.codex/config.toml  opencode.json
#                                  the server entry, wired by lib/wire.py; it
#                                  never holds the key
#   ~/.claude/rules/  ~/.codex/memories/  ~/.config/opencode/instructions/
#                                  tavily-search.md, the rule that tells the
#                                  model when to use it
#
# Needs python3 (3.8 or newer) and npx (Node.js). Idempotent: a second run
# changes nothing. A file it would overwrite with different content is backed up
# to ~/.local/state/tavily-search/backups/ first. Nothing outside $HOME is
# written.
set -euo pipefail

# Not ${1/#$HOME/\~}: bash 3.2, the one macOS ships, keeps the backslash.
tilde() { case "$1" in "$HOME"*) printf '~%s' "${1#"$HOME"}" ;; *) printf '%s' "$1" ;; esac; }

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/tavily-search"
RULE="tavily-search.md"
DRY_RUN=0
WITH_RULE=1
ONLY_IDE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)        DRY_RUN=1 ;;
        --no-rule)        WITH_RULE=0 ;;
        # A bare `shift` past the last argument would end the script silently
        # under set -e; say what is missing instead.
        --ide)            [ $# -ge 2 ] || { echo "--ide needs a value: claude, codex or opencode" >&2; exit 2; }
                          ONLY_IDE="$2"; shift ;;
        # The header comment, however long it gets: up to the first code line.
        -h|--help)        awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
        *)                echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done
case "$ONLY_IDE" in ""|claude|codex|opencode) ;; *) echo "--ide: claude, codex or opencode" >&2; exit 2 ;; esac

say() { printf '%s\n' "$*"; }
bad() { printf '%s\n' "$*" >&2; }

command -v python3 >/dev/null 2>&1 || { bad "tavily-search needs python3 (3.8 or newer)"; exit 1; }
python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))' || { bad "tavily-search needs python 3.8 or newer"; exit 1; }

STAMP="$(date +%Y%m%d-%H%M%S)"

# install_file SRC DST TAG — copy if missing or different; back up what it
# replaces, as TAG-<name>: the three assistants' copies of one rule share a
# name, and one STAMP, so without the tag each would overwrite the last.
install_file() {
    local src="$1" dst="$2" tag="$3"
    if [ -f "$dst" ] && [ ! -L "$dst" ] && cmp -s "$src" "$dst"; then
        say "    = $(tilde "$dst")"; return
    fi
    if [ "$DRY_RUN" -eq 1 ]; then say "    would write $(tilde "$dst")"; return; fi
    mkdir -p "$(dirname "$dst")"
    if [ -e "$dst" ] || [ -L "$dst" ]; then
        if [ -f "$dst" ] && [ ! -L "$dst" ]; then
            mkdir -p "$STATE/backups" && chmod 700 "$STATE" "$STATE/backups"
            cp -p "$dst" "$STATE/backups/${tag:+$tag-}$(basename "$dst").bak.$STAMP"
        fi
        rm -f "$dst"
        say "    ~ $(tilde "$dst")"
    else
        say "    + $(tilde "$dst")"
    fi
    install -m 0644 "$src" "$dst"
}

# ---------------------------------------------------------------- the server
say "server: $(python3 "$SRC/lib/wire.py" package)"
if ! command -v npx >/dev/null 2>&1; then
    bad "  npx is not installed — the assistants start the server with npx."
    bad "  Install Node.js (it brings npx), then run this again:"
    if [ "$(uname -s)" = "Darwin" ] && command -v brew >/dev/null 2>&1; then
        bad "    brew install node"
    fi
    bad "    https://nodejs.org/"
    # --dry-run still shows what the configuration would get.
    [ "$DRY_RUN" -eq 1 ] || exit 1
    bad "  --dry-run: going on to the configuration."
else
    say "    = npx found ($(command -v npx))"
fi

# ---------------------------------------------------------------- key
# Before anything is written: the entries are where an old key is read from, and
# wiring takes it out of them.
KEY_FILE="$(python3 "$SRC/lib/wire.py" keyfile)"
KEY_ARGS=(key)
[ "$DRY_RUN" -eq 1 ] && KEY_ARGS+=(--dry-run)
say "key:"
key_out=""
key_rc=0
key_out="$(python3 "$SRC/lib/wire.py" "${KEY_ARGS[@]}")" || key_rc=$?
[ -z "$key_out" ] || say "$key_out"
# Exit 2 means two things: no key anywhere (wire.py says so on stdout: ask for
# it), or a key it will not use (a link, blanks inside, another key in an entry,
# a mode that is not ours to change): the reason is on stderr, and nothing has
# been written.
if [ "$key_rc" -eq 2 ]; then
    case "$key_out" in
        *"no API key in "*)
            if [ "$DRY_RUN" -eq 1 ]; then
                say "    would ask for the API key: none found"
                key_rc=0
            elif [ -t 0 ]; then
                # The typed key is not an exported one: it is not in anyone's profile.
                printf '    Tavily API key (not shown): ' >&2
                typed=""
                IFS= read -rs typed || true
                printf '\n' >&2
                key_rc=0
                key_out="$(TAVILY_API_KEY="$typed" python3 "$SRC/lib/wire.py" key)" || key_rc=$?
                unset typed
                [ -z "$key_out" ] || say "$key_out"
                key_out=""
            fi ;;
        *)  bad "  the key was not used — see above; nothing was written."
            exit 2 ;;
    esac
fi
case "$key_rc" in
    0|3) ;;
    2)   bad "  no API key: set TAVILY_API_KEY or create $(tilde "$KEY_FILE") (mode 0600), then run this again."
         exit 2 ;;
    *)   bad "  the key file could not be written — see above"; exit 1 ;;
esac
KEY_FROM_ENV=0
case "$key_out" in *"written from TAVILY_API_KEY") KEY_FROM_ENV=1 ;; esac
backups_now() { { find "$STATE/backups" -type f 2>/dev/null || true; } | sort; }
backups_before="$(backups_now)"

# ---------------------------------------------------------------- proxy
# Every assistant starts the server through it, so it is installed first.
say "proxy:"
install_file "$SRC/lib/proxy.py" "$(python3 "$SRC/lib/wire.py" proxy)" ""

# ---------------------------------------------------------------- assistants
found=0
failed=0
for ide in claude codex opencode; do
    [ -n "$ONLY_IDE" ] && [ "$ide" != "$ONLY_IDE" ] && continue
    case "$ide" in
        claude)   dir="$HOME/.claude";          rules="$HOME/.claude/rules" ;;
        codex)    dir="$HOME/.codex";           rules="$HOME/.codex/memories" ;;
        opencode) dir="$HOME/.config/opencode"; rules="$HOME/.config/opencode/instructions" ;;
    esac
    if [ ! -d "$dir" ]; then
        say "$ide: not installed here ($(tilde "$dir") missing) — skipped"
        continue
    fi
    found=$((found + 1))
    say "$ide:"
    [ "$WITH_RULE" -eq 1 ] && install_file "$SRC/rules/$RULE" "$rules/$RULE" "$ide"
    args=("$ide")
    [ "$WITH_RULE" -eq 1 ] || args+=(--no-rule)
    [ "$DRY_RUN" -eq 1 ] && args+=(--dry-run)
    rc=0
    python3 "$SRC/lib/wire.py" "${args[@]}" || rc=$?
    case "$rc" in 0|3) ;; *) failed=$((failed + 1)) ;; esac
done

if [ "$found" -eq 0 ]; then
    bad "no assistant found: none of ~/.claude, ~/.codex, ~/.config/opencode exists"
    exit 1
fi
[ "$failed" -eq 0 ] || { bad "$failed assistant(s) not wired — see above"; exit 1; }
[ "$DRY_RUN" -eq 1 ] && exit 0
# The backups of this run may hold the old key: say where, once. -f of the key
# file hands grep the key as a pattern, so it never appears in an argument list.
while IFS= read -r f; do
    [ -n "$f" ] || continue
    if grep -qF -f "$KEY_FILE" "$f" 2>/dev/null; then
        say "note: a backup made by this run still holds the old key: $(tilde "$STATE/backups")"
        break
    fi
done < <(backups_now | grep -vxFf <(printf '%s\n' "$backups_before") || true)
[ "$KEY_FROM_ENV" -eq 0 ] ||
    say "note: the key now lives in $(tilde "$KEY_FILE"); TAVILY_API_KEY can be removed from your shell profile."
say "done. Restart the assistants that are running: they read MCP servers at start."
