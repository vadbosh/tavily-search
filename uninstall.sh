#!/usr/bin/env bash
# Remove tavily-search — Linux / macOS.
#
#   ./uninstall.sh              remove from every assistant
#   ./uninstall.sh --dry-run    print what would happen, change nothing
#   ./uninstall.sh --ide NAME   only claude, codex or opencode
#   ./uninstall.sh --purge-key  also delete the API key file
#
# Takes out the tavily server entry (active or parked), the rule file and its
# references, and the proxy. The key file stays unless --purge-key is given: it
# is your secret, and installing again should not ask for it again. Configuration
# files, and a rule edited by hand, are backed up first, to
# ~/.local/state/tavily-search/backups/ (a backup of an entry that held the key
# in its env still holds it). npx's cache is left alone.
#
# Removing an entry takes its key out of the configuration, so the key is checked
# first, as install.sh checks it, before anything is removed. An entry holds a
# key and the key file does not exist: the key is saved to the key file. The key
# file holds another key than an entry (--purge-key included): the script stops
# with exit 2 and names the files, never the keys. TAVILY_API_KEY is not read.
set -euo pipefail

tilde() { case "$1" in "$HOME"*) printf '~%s' "${1#"$HOME"}" ;; *) printf '%s' "$1" ;; esac; }

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RULE="tavily-search.md"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/tavily-search"
STAMP="$(date +%Y%m%d-%H%M%S)"
DRY_RUN=0
PURGE_KEY=0
ONLY_IDE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)    DRY_RUN=1 ;;
        --purge-key)  PURGE_KEY=1 ;;
        --ide)        [ $# -ge 2 ] || { echo "--ide needs a value: claude, codex or opencode" >&2; exit 2; }
                      ONLY_IDE="$2"; shift ;;
        # The header comment, however long it gets: up to the first code line.
        -h|--help)    awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
        *)            echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done
case "$ONLY_IDE" in ""|claude|codex|opencode) ;; *) echo "--ide: claude, codex or opencode" >&2; exit 2 ;; esac
command -v python3 >/dev/null 2>&1 || { echo "uninstall needs python3" >&2; exit 1; }

# ---------------------------------------------------------------- key
bad() { printf '%s\n' "$*" >&2; }
KEY_FILE="$(python3 "$SRC/lib/wire.py" keyfile)"
KEY_ARGS=(key --entries-only)
[ "$DRY_RUN" -eq 1 ] && KEY_ARGS+=(--dry-run)
key_out=""
key_rc=0
key_out="$(python3 "$SRC/lib/wire.py" "${KEY_ARGS[@]}")" || key_rc=$?
case "$key_rc" in
    # 3: the key file is there and holds the key; its "(kept)" line says nothing new.
    0|3) key_out="$(printf '%s\n' "$key_out" | grep -v '(kept)$' || true)"
         [ -z "$key_out" ] || printf 'key:\n%s\n' "$key_out" ;;
    # 2 and "no API key": no entry holds a key of its own, nothing to save.
    # 2 otherwise: a key wire.py will not use; the reason is on stderr.
    2)   case "$key_out" in
             *"no API key in "*) ;;
             *) bad "the key was not used — see above; nothing was removed."; exit 2 ;;
         esac ;;
    *)   bad "the key file could not be written — see above; nothing was removed."; exit 1 ;;
esac
backups_now() { { find "$STATE/backups" -type f 2>/dev/null || true; } | sort; }
backups_before="$(backups_now)"

failed=0
for ide in claude codex opencode; do
    [ -n "$ONLY_IDE" ] && [ "$ide" != "$ONLY_IDE" ] && continue
    case "$ide" in
        claude)   rules="$HOME/.claude/rules" ;;
        codex)    rules="$HOME/.codex/memories" ;;
        opencode) rules="$HOME/.config/opencode/instructions" ;;
    esac
    printf '%s:\n' "$ide"
    if [ -e "$rules/$RULE" ]; then
        if [ "$DRY_RUN" -eq 1 ]; then printf '    would remove %s\n' "$(tilde "$rules/$RULE")"
        else
            # A copy edited by hand is kept, as install.sh keeps what it overwrites.
            if [ -f "$rules/$RULE" ] && ! cmp -s "$SRC/rules/$RULE" "$rules/$RULE"; then
                mkdir -p "$STATE/backups" && chmod 700 "$STATE" "$STATE/backups"
                # Named by assistant: the three copies share a name and a STAMP.
                cp -p "$rules/$RULE" "$STATE/backups/$ide-$RULE.bak.$STAMP"
                printf '    edited copy kept in %s\n' "$(tilde "$STATE/backups/$ide-$RULE.bak.$STAMP")"
            fi
            rm -f "$rules/$RULE"; printf '    - %s\n' "$(tilde "$rules/$RULE")"
        fi
    fi
    args=("$ide" --remove)
    [ "$DRY_RUN" -eq 1 ] && args+=(--dry-run)
    rc=0
    python3 "$SRC/lib/wire.py" "${args[@]}" || rc=$?
    case "$rc" in 0|3) ;; *) failed=$((failed + 1)) ;; esac
done
[ "$failed" -eq 0 ] || { echo "$failed assistant(s) not cleaned — see above" >&2; exit 1; }

# The proxy serves every assistant: it goes only when all of them are cleaned.
proxy="$(python3 "$SRC/lib/wire.py" proxy)"
if [ -z "$ONLY_IDE" ] && [ -e "$proxy" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then printf 'would remove %s\n' "$(tilde "$proxy")"
    else
        # A proxy edited by hand is kept, as install.sh keeps one it overwrites.
        if [ -f "$proxy" ] && ! cmp -s "$SRC/lib/proxy.py" "$proxy"; then
            mkdir -p "$STATE/backups" && chmod 700 "$STATE" "$STATE/backups"
            cp -p "$proxy" "$STATE/backups/$(basename "$proxy").bak.$STAMP"
            printf 'edited copy kept in %s\n' "$(tilde "$STATE/backups/$(basename "$proxy").bak.$STAMP")"
        fi
        rm -f "$proxy"; rmdir "$(dirname "$proxy")" 2>/dev/null || true; printf -- '- %s\n' "$(tilde "$proxy")"
    fi
fi

# The backups of this run may hold the old key: say where, once. -f of the key
# file hands grep the key as a pattern, so it never appears in an argument list.
if [ "$DRY_RUN" -eq 0 ]; then
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        if grep -qF -f "$KEY_FILE" "$f" 2>/dev/null; then
            printf 'note: a backup made by this run still holds the old key: %s\n' "$(tilde "$STATE/backups")"
            break
        fi
    done < <(backups_now | grep -vxFf <(printf '%s\n' "$backups_before") || true)
fi

# The key stays unless asked: it is the user's secret, and not ours to lose.
keyfile="$KEY_FILE"
if [ "$PURGE_KEY" -eq 1 ] && [ -e "$keyfile" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then printf 'would remove %s\n' "$(tilde "$keyfile")"
    else rm -f "$keyfile"; rmdir "$(dirname "$keyfile")" 2>/dev/null || true; printf -- '- %s\n' "$(tilde "$keyfile")"; fi
elif [ -e "$keyfile" ]; then
    printf 'key file kept: %s (--purge-key removes it)\n' "$(tilde "$keyfile")"
fi
