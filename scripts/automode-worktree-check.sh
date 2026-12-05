#!/usr/bin/env bash
#
# Does the personal auto-mode context name the directory a session must be able to use?
#
#   scripts/automode-worktree-check.sh [<path>]
#     <path>  default: ${SUPERSET_HOME_DIR:-$HOME/.paradev}/worktrees  (the platform worktree home)
#
# Reads ${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json, every string under `.autoMode`, pulls the
# path tokens out of that prose and compares them with <path>. docs/adr/0049.
#
#   exit 0  covered         a named path is <path> or contains it
#   exit 1  gap             a `*/worktrees` root is named, nothing named contains <path>
#   exit 2  not applicable  no jq, no settings file, no autoMode, or no `*/worktrees` root named
#
# Stdout is one line. It carries path tokens only (under $HOME shown as `~/...`), never the prose:
# the settings file is a person's permission policy and may say more than the paths.
#
# NEVER writes anything, NEVER `set -x` (the xtrace line would print the prose).
#
# shortcut: prose cannot say allow from deny, so a path named in a DENY sentence reads as covered,
# and a context that names no worktrees root is never flagged. Upgrade if Claude Code ever exposes
# structured auto-mode rules.
#
set -uo pipefail

path="${1:-${SUPERSET_HOME_DIR:-$HOME/.paradev}/worktrees}"
settings="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"

tilde='~'
show() { printf '%s' "${1/#$HOME/$tilde}"; }
na() { printf '%s\n' "$1"; exit 2; }

command -v jq >/dev/null 2>&1 || na "jq not on PATH"
[ -f "$settings" ] || na "no $(show "$settings")"
jq -e 'has("autoMode")' "$settings" >/dev/null 2>&1 || na "no autoMode in $(show "$settings")"

# A leading ~, $HOME or ${HOME} becomes $HOME; trailing `.` and `/` (sentence end, `dir/`) go.
tokens="$(jq -r '[.autoMode | .. | strings] | .[]' "$settings" 2>/dev/null \
  | grep -oE '(~|\$HOME|\$\{HOME\})?/[A-Za-z0-9._@+-][A-Za-z0-9._@+/-]*' \
  | sed -e 's|^~|'"$HOME"'|' -e 's|^\$HOME|'"$HOME"'|' -e 's|^\${HOME}|'"$HOME"'|' -e 's|[./]*$||' \
  | sort -u)"

roots="$(printf '%s\n' "$tokens" | grep -E '/worktrees$' || true)"
[ -n "$roots" ] || na "auto-mode context names no worktree root"

phys="$(cd -P "$path" 2>/dev/null && pwd -P || true)"
while IFS= read -r t; do
  [ -n "$t" ] || continue
  case "$path" in "$t"|"$t"/*) printf 'auto-mode context covers %s (via %s)\n' "$(show "$path")" "$(show "$t")"; exit 0 ;; esac
  case "$phys" in "$t"|"$t"/*) printf 'auto-mode context covers %s (via %s)\n' "$(show "$path")" "$(show "$t")"; exit 0 ;; esac
done <<EOF
$tokens
EOF

printf 'auto-mode context names worktree root(s) %s, none contains %s\n' \
  "$(printf '%s\n' "$roots" | while IFS= read -r r; do show "$r"; printf ' '; done | sed 's/ $//')" "$(show "$path")"
exit 1
