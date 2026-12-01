#!/usr/bin/env bash
#
# aiworks-gc.sh  (`aiworks gc`) — reclaim disk from Paradev worktrees, WITHOUT ever making
# two worktrees wait for each other.
#
# THE PROBLEM
#   Paradev's UI "Delete" removes the workspace row but leaves behind (measured, 2026-08-06):
#     * the worktree DIRECTORY tree, build artifacts and all,
#     * the `git worktree` registration + .git/worktrees/<name> metadata in the parent repo,
#     * the local branch.
#   The slack-dispatch service leaks the same way, harder: it creates a worktree per @-mention
#   and has no cleanup path at all (only a manual one-liner in its RUNBOOK). One OFB project
#   had 16.4 GiB of orphaned worktrees and a further 24.8 GiB of build artifacts.
#
# THE PARALLELISM INVARIANT  (the whole reason this is a reaper and not a shared cache)
#   Every worktree must stay able to build CONCURRENTLY with every other worktree. That rules
#   out the obvious disk fix — a shared CARGO_TARGET_DIR — because cargo takes an EXCLUSIVE
#   lock per target directory, so a second worktree's `cargo build` would block on the first.
#   The same objection applies to any shared, mutable, lock-guarded build dir.
#
#   So this script never creates shared state. It only DELETES per-worktree state, and only
#   from worktrees it has proven are idle. Three invariants, all enforced below:
#
#     I1. Nothing is ever made shared. Each worktree keeps its own target/ and node_modules.
#         There is no new lock, no new contention point, no change to how a build runs.
#     I2. Nothing is touched unless provably idle — three INDEPENDENT liveness checks
#         (recent mtime · held cargo lock · a process cwd inside), any one of which vetoes.
#     I3. --force relaxes the GIT safety refusal (dirty / unpushed) and NEVER the liveness
#         checks from I2. Deleting target/ under a running build corrupts it; no flag buys that.
#
#   The rebuild cost that I1 implies is answered separately, and also without shared locks:
#   `--enable-sccache` wires a compilation cache that is a concurrency-safe SERVER rather than
#   a locked directory, so a reaped worktree rebuilds from cache while others build in parallel.
#
# SOURCE OF TRUTH
#   Which workspaces still exist is read from `paradev ws list --local --json`, never from
#   ~/.paradev/*.sqlite. Reading the sqlite file directly under-reported live workspaces in
#   testing (it missed 2 of 6, including a 17 GiB one) — a GC that trusts it deletes live work.
#
# Usage: aiworks-gc.sh [selector…] [options]
#
#   Selectors — with NONE, every category is REPORTED and nothing is changed:
#     --orphans        reap worktrees Paradev no longer lists (the UI-Delete leftovers)
#     --artifacts      reap target/ + node_modules from IDLE worktrees, live ones included
#     --dispatch       reap slack/req-* dispatch worktrees past their TTL
#     --caches         clear host tool caches: uv · pnpm store · npm · puppeteer · Homebrew ·
#                      Xcode DerivedData (all regenerable)
#     --docker         docker build cache + every image NO container uses + unattached BUILD-CACHE
#                      volumes (target / cargo-home / node_modules …). Never a database volume,
#                      never anything a container — running or stopped — still references
#     --claude         reap Claude Code worktrees (<workspace>/.claude/worktrees/*) idle past the TTL
#     --all            all six — the one command that reclaims everything that regenerates
#     --volumes        every OTHER unattached docker volume. NOT in --all and never scheduled:
#                      a local database lives in one, and it does not come back. The bare report
#                      lists what it would take
#
#   --artifacts also sweeps the WORKSPACE this script lives in (its primary clones and every
#   worktree nested under it), exactly as if it were passed as --path. AIWORKS_GC_ROOT overrides
#   the root; set it empty to switch that off.
#
#   Options:
#     --project NAME   only this Paradev project (default: every project)
#     --path DIR       (repeatable) also sweep target/ + node_modules under DIR, for checkouts that
#                      are not Paradev worktrees. Implies --artifacts. Same liveness checks, run per
#                      project; target/ is only cleared beside a Cargo.toml.
#     --idle-days N    (--artifacts) idle threshold, default 3 (7 for the scheduled job)
#     --ttl-days N     (--dispatch, --claude) age threshold, default 7
#     -n, --dry-run    print what WOULD happen; change nothing
#     -f, --force      remove even when dirty/unpushed (never overrides the liveness checks)
#     --enable-sccache one-time host setup: install sccache + wire it as rustc-wrapper
#     -v, --verbose    per-candidate detail, including why something was skipped
#     -h, --help       show this help
#
#   Scheduling — slack-dispatch sweeps its OWN worktrees (see its sweeper.py), but nothing
#   collects the UI-Delete leftovers, which is the larger leak and has nothing to do with
#   that service. Install a weekly job so it does not depend on remembering:
#     --install-schedule    weekly `--orphans --artifacts --claude --caches --docker` (macOS launchd; prints the cron
#                           line to add by hand on other platforms). Honours --idle-days.
#     --uninstall-schedule  remove it
#     --schedule-status     installed? when did it last run?
#
set -uo pipefail

# ── logging ──────────────────────────────────────────────────────────────────────
c_step=$'\033[1;36m'; c_ok=$'\033[1;32m'; c_warn=$'\033[1;33m'; c_err=$'\033[1;31m'; c_dim=$'\033[2m'; c_off=$'\033[0m'
[[ -t 1 ]] || { c_step=; c_ok=; c_warn=; c_err=; c_dim=; c_off=; }
VERBOSE=0
step() { printf '\n%s==> %s%s\n' "$c_step" "$*" "$c_off"; }
ok()   { printf '    %s✓ %s%s\n' "$c_ok" "$*" "$c_off"; }
dim()  { [[ "$VERBOSE" -eq 1 ]] && printf '    %s%s%s\n' "$c_dim" "$*" "$c_off"; return 0; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    %s! %s%s\n' "$c_warn" "$*" "$c_off"; }
die()  { printf '%serror: %s%s\n' "$c_err" "$*" "$c_off" >&2; exit 1; }

# ── args ──────────────────────────────────────────────────────────────────────────
DO_ORPHANS=0 DO_ARTIFACTS=0 DO_DISPATCH=0 DO_CACHES=0 DO_DOCKER=0 DO_CLAUDE=0 DO_VOLUMES=0 REPORT_ONLY=1
EXTRA_PATHS=()
DRY=0 FORCE=0 IDLE_DAYS=3 TTL_DAYS=7 PROJECT= SCCACHE=0 IDLE_SET=0 SCHEDULE=
usage() { sed -n '2,/^set -uo/p' "$0" | sed 's/^# \{0,1\}//; s/^#//' | sed '$d'; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --orphans)   DO_ORPHANS=1;  REPORT_ONLY=0; shift ;;
    --artifacts) DO_ARTIFACTS=1; REPORT_ONLY=0; shift ;;
    --dispatch)  DO_DISPATCH=1; REPORT_ONLY=0; shift ;;
    --caches)    DO_CACHES=1;   REPORT_ONLY=0; shift ;;
    --docker)    DO_DOCKER=1;   REPORT_ONLY=0; shift ;;
    --claude)    DO_CLAUDE=1;   REPORT_ONLY=0; shift ;;
    --volumes)   DO_VOLUMES=1;  REPORT_ONLY=0; shift ;;
    --all)       DO_ORPHANS=1; DO_ARTIFACTS=1; DO_DISPATCH=1; DO_CACHES=1; DO_DOCKER=1; DO_CLAUDE=1; REPORT_ONLY=0; shift ;;
    --path)      EXTRA_PATHS+=("${2:?--path needs a directory}"); DO_ARTIFACTS=1; REPORT_ONLY=0; shift 2 ;;
    --project)   PROJECT="${2:?--project needs a name}"; shift 2 ;;
    --idle-days) IDLE_DAYS="${2:?--idle-days needs a number}"; IDLE_SET=1; shift 2 ;;
    --ttl-days)  TTL_DAYS="${2:?--ttl-days needs a number}"; shift 2 ;;
    --install-schedule)   SCHEDULE=install; shift ;;
    --uninstall-schedule) SCHEDULE=uninstall; shift ;;
    --schedule-status)    SCHEDULE=status; shift ;;
    --enable-sccache) SCCACHE=1; shift ;;
    -n|--dry-run) DRY=1; shift ;;
    -f|--force)   FORCE=1; shift ;;
    -v|--verbose) VERBOSE=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) die "unknown option: $1   (see -h)" ;;
  esac
done
[[ "$IDLE_DAYS" =~ ^[0-9]+$ ]] || die "--idle-days must be a whole number of days"
[[ "$TTL_DAYS"  =~ ^[0-9]+$ ]] || die "--ttl-days must be a whole number of days"
# No selector: report every category, touch nothing. Reporting is always safe. A bare
# --enable-sccache / --*-schedule is a host-setup action on its own, not a reason to sweep.
if [[ "$REPORT_ONLY" -eq 1 && "$SCCACHE" -eq 0 && -z "$SCHEDULE" ]]; then
  DO_ORPHANS=1; DO_ARTIFACTS=1; DO_DISPATCH=1; DO_CACHES=1; DO_DOCKER=1; DO_CLAUDE=1; DRY=1
fi

WT_ROOT="${SUPERSET_HOME_DIR:-$HOME/.paradev}/worktrees"
# The workspace this script belongs to: the MAIN worktree of its repo, so a run from inside a
# Paradev or Claude worktree still resolves to the primary checkout, where the big target/ is.
# Unset derives it; set-but-empty disables it (the selftest does, to stay hermetic).
if [[ -z "${AIWORKS_GC_ROOT+x}" ]]; then
  AIWORKS_GC_ROOT="$(git -C "$(dirname "$0")" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')"
fi
WS_ROOT="$AIWORKS_GC_ROOT"
FREED_KB=0

# ── helpers ───────────────────────────────────────────────────────────────────────

human() {  # KiB -> human
  awk -v k="${1:-0}" 'BEGIN{
    if (k >= 1048576) printf "%.1f GiB", k/1048576;
    else if (k >= 1024) printf "%.0f MiB", k/1024;
    else printf "%d KiB", k;
  }'
}

size_kb() { du -sk "$1" 2>/dev/null | awk '{print $1}'; }

# The set of worktree paths Paradev still knows about. Authoritative — see SOURCE OF TRUTH.
# Emits one absolute path per line. Fails loud: an empty/failed listing must NOT be read as
# "nothing is alive", which would make every worktree look like an orphan.
live_paths() {
  local out
  out="$(paradev ws list --local --json 2>/dev/null)" || return 1
  [[ -n "$out" ]] || return 1
  printf '%s' "$out" | jq -e -r '.[].worktreePath | select(. != null and . != "")' 2>/dev/null
}

# Paradev's workspace id for a path (empty when it is not a live workspace).
live_id_for() {
  paradev ws list --local --json 2>/dev/null \
    | jq -r --arg p "$1" '.[] | select(.worktreePath == $p) | .id' 2>/dev/null | head -1
}

# ── I2: liveness. Three independent checks; ANY hit means "in use, do not touch". ────────
# Returns 0 (busy) / 1 (idle) and echoes the reason when busy.

busy_recent_mtime() {  # $1 dir, $2 days — cheap: -quit stops at the first recent file
  local hit
  hit="$(find "$1" -newermt "-${2} days" -print -quit 2>/dev/null)"
  [[ -n "$hit" ]]
}

busy_cargo_lock() {  # a cargo build holds target/<profile>/.cargo-lock open
  local lock
  while IFS= read -r lock; do
    [[ -n "$lock" ]] || continue
    if lsof -t -- "$lock" >/dev/null 2>&1; then return 0; fi
  done < <(find "$1" -maxdepth 4 -name .cargo-lock -type f 2>/dev/null)
  return 1
}

busy_process_cwd() {  # any running process whose cwd sits inside the tree
  # lsof reports the PHYSICAL path, so compare physical to physical. Skipping this made the
  # check silently useless under a symlinked ancestor (/var -> /private/var on macOS) — a
  # safety check that never fires is worse than none, because it is trusted.
  local p; p="$(cd "$1" 2>/dev/null && pwd -P)" || p="$1"
  # One lsof pass over cwd descriptors only — no directory walk, so this stays fast.
  # awk/index rather than grep: a worktree path is data, not a regex (a `.` in a branch
  # name would otherwise match any character and produce a false "busy").
  lsof -a -d cwd -F n 2>/dev/null \
    | awk -v p="n$p" 'index($0, p) == 1 { c = substr($0, length(p) + 1, 1); if (c == "" || c == "/") { found = 1; exit } } END { exit !found }'
}

busy_reason() {  # echoes a reason and returns 0 when busy; returns 1 when idle
  local wt="$1" days="${2:-0}"
  if [[ "$days" -gt 0 ]] && busy_recent_mtime "$wt" "$days"; then
    echo "touched within ${days}d"; return 0
  fi
  if busy_cargo_lock "$wt";   then echo "cargo lock held"; return 0; fi
  if busy_process_cwd "$wt";  then echo "a process is cwd'd inside"; return 0; fi
  return 1
}

# ── git safety: the candidate itself AND every repo nested inside it ─────────────────
# A Paradev workspace of this workspace contains ~21 nested product clones, each with its
# own state. Checking only the top level would happily delete a colleague's afternoon.
git_unsafe_reason() {
  local root="$1" gitpath repo dirty ahead
  while IFS= read -r gitpath; do
    [[ -n "$gitpath" ]] || continue
    repo="$(dirname "$gitpath")"
    dirty="$(git -C "$repo" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
    [[ "${dirty:-0}" -gt 0 ]] && { echo "${repo#$root/} has $dirty uncommitted file(s)"; return 0; }
    ahead="$(git -C "$repo" log --oneline '@{u}..' 2>/dev/null | wc -l | tr -d ' ')"
    [[ "${ahead:-0}" -gt 0 ]] && { echo "${repo#$root/} has $ahead unpushed commit(s)"; return 0; }
  done < <(find "$root" -maxdepth 2 -name .git 2>/dev/null)
  return 1
}

# ── removal ───────────────────────────────────────────────────────────────────────
# Three shapes live under worktrees/: a real git worktree (.git is a FILE pointing at the
# parent's .git/worktrees/<name>), a standalone clone (.git is a DIR), and a plain session
# dir (no .git at all). Only the first needs git told about it.
remove_worktree() {
  local wt="$1" kb parent branch
  kb="$(size_kb "$wt")"; kb="${kb:-0}"
  if [[ "$DRY" -eq 1 ]]; then
    info "would remove  $wt  ($(human "$kb"))"
    FREED_KB=$((FREED_KB + kb)); return 0
  fi
  if [[ -f "$wt/.git" ]]; then
    parent="$(sed -n 's/^gitdir: //p' "$wt/.git" | sed 's#/\.git/worktrees/.*##')"
    # Read the BRANCH from the worktree, not the .git/worktrees/<name> directory: git names
    # that directory after the last path segment, so branch `slack/req-x` lives in `req-x`
    # and deleting by the directory name would silently miss the branch.
    branch="$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null)"
    if [[ -n "$parent" && -d "$parent/.git" ]]; then
      git -C "$parent" worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt"
      git -C "$parent" worktree prune >/dev/null 2>&1
      # -d, never -D: an unmerged branch survives on purpose.
      [[ -n "$branch" && "$branch" != HEAD ]] && git -C "$parent" branch -d "$branch" >/dev/null 2>&1
    else
      rm -rf "$wt"
    fi
  else
    rm -rf "$wt"
  fi
  [[ -e "$wt" ]] && { warn "could not fully remove $wt"; return 1; }
  ok "removed  $wt  ($(human "$kb"))"
  FREED_KB=$((FREED_KB + kb))
}

# ── discovery ─────────────────────────────────────────────────────────────────────
# Classify each dir under worktrees/<project>/ against the live set:
#   exact match            -> ALIVE     (a real workspace; never an orphan)
#   prefix of a live path  -> CONTAINER (e.g. `slack/` holding slack/req-*; descend into it)
#   neither                -> ORPHAN    (stop; do not descend — its children are its content)
# Deriving "container" from the live set rather than hardcoding `slack/` is what makes this
# correct for any branch name with a / in it.
LIVE_LIST=""
classify() {
  local p="$1"
  grep -qxF "$p" <<<"$LIVE_LIST" && { echo alive; return; }
  grep -q "^${p}/" <<<"$LIVE_LIST" && { echo container; return; }
  echo orphan
}

ALIVE=() ORPHANS=()
discover() {
  local dir="$1" depth="$2" kind child
  [[ "$depth" -gt 3 ]] && return 0
  for child in "$dir"/*; do
    [[ -d "$child" ]] || continue
    kind="$(classify "$child")"
    case "$kind" in
      alive)     ALIVE+=("$child") ;;
      container) discover "$child" $((depth + 1)) ;;
      orphan)    ORPHANS+=("$child") ;;
    esac
  done
}

# ── host tool caches (--caches) ───────────────────────────────────────────────────
# Host-wide and regenerable, nothing to do with worktrees, so the worktree liveness and git
# checks do not apply — each tool's own lock is the guard. A cache in use (uv holds a lock
# while any `uv run`/`uvx` lives, e.g. an MCP server) is skipped with a warning, never forced:
# the next run gets it.
clear_cache() {  # $1 label · $2 dir to size (may be empty) · $3.. the command that clears it
  local label="$1" dir="$2" before=0 after=0; shift 2
  [[ -n "$dir" && -d "$dir" ]] && before="$(size_kb "$dir")"; before="${before:-0}"
  if [[ "$DRY" -eq 1 ]]; then
    info "would clear  $label  (up to $(human "$before"))"; FREED_KB=$((FREED_KB + before)); return 0
  fi
  if "$@" >/dev/null 2>&1; then
    [[ -n "$dir" && -d "$dir" ]] && after="$(size_kb "$dir")"; after="${after:-0}"
    ok "cleared  $label  ($(human $((before - after))))"; FREED_KB=$((FREED_KB + before - after))
  else
    warn "skip  $label  — \`$*\` failed (in use? re-run when idle)"
  fi
}

clear_host_caches() {
  step "Host tool caches"
  local n=0
  if command -v uv >/dev/null 2>&1; then
    n=1; clear_cache "uv cache" "$(uv cache dir 2>/dev/null)" env UV_LOCK_TIMEOUT=10 uv cache clean
  fi
  if command -v pnpm >/dev/null 2>&1; then
    n=1; clear_cache "pnpm store (unreferenced packages)" "$(pnpm store path 2>/dev/null)" pnpm store prune
  fi
  if command -v npm >/dev/null 2>&1; then
    n=1; clear_cache "npm cache" "$(npm config get cache 2>/dev/null)" npm cache clean --force
  fi
  if [[ -d "$HOME/.cache/puppeteer" ]]; then
    n=1; clear_cache "puppeteer browsers" "$HOME/.cache/puppeteer" rm -rf "$HOME/.cache/puppeteer"
  fi
  if command -v brew >/dev/null 2>&1; then
    n=1; clear_cache "Homebrew downloads + old versions" "$(brew --cache 2>/dev/null)" brew cleanup --prune=all -s
  fi
  local dd="$HOME/Library/Developer/Xcode/DerivedData"
  if [[ -d "$dd" ]]; then
    n=1
    # Xcode's own lock is the app being open: deleting under a running build corrupts it.
    if pgrep -x Xcode >/dev/null 2>&1; then warn "skip  Xcode DerivedData  — Xcode is running (quit it, re-run)"
    else clear_cache "Xcode DerivedData" "$dd" rm -rf "$dd"; fi
  fi
  [[ "$n" -eq 0 ]] && info "no known caches present"
  return 0
}

# ── docker (--docker) ─────────────────────────────────────────────────────────────
# Everything docker can rebuild or re-pull: the build cache, every image no container uses, and
# unattached build-cache volumes. Containers are never touched, and neither is anything one of
# them — running OR stopped — references. A volume that is not a build cache is where a local
# database lives: only the explicit --volumes takes it, never --all.
docker_kb() {  # docker's decimal size string ("48.79GB") -> KiB
  awk -v s="$1" 'BEGIN{ n = s + 0; u = s; sub(/^[0-9.]+/, "", u)
    m = (u == "TB") ? 1e12 : (u == "GB") ? 1e9 : (u == "MB") ? 1e6 : (u == "kB") ? 1e3 : 1
    printf "%d", n * m / 1024 }'
}

# Volumes that are provably a BUILD CACHE and provably unattached. Two independent conditions,
# both required: no container — running OR stopped — references it (Links == 0), and its name
# says build cache. A database volume matches neither name, so it is out of reach by
# construction, and `docker volume rm` (never -f) is a third guard: docker itself refuses a
# volume in use. Emits "name<TAB>size" per volume. $1 = cache (those) | other (the unattached rest).
unattached_volumes() {
  local want="$1" name size kind
  while IFS=$'\t' read -r name size; do
    case "$name" in
      *target*|*cargo-home*|*cargo_home*|*cargo-registry*|*cargo-cache*|*sccache*|*node_modules*|*build-cache*) kind=cache ;;
      *) kind=other ;;
    esac
    [[ "$kind" == "$want" ]] && printf '%s\t%s\n' "$name" "$size"
  done < <(docker system df -v --format '{{json .Volumes}}' 2>/dev/null \
             | jq -r '.[]? | select((.Links | tostring) == "0") | [.Name, .Size] | @tsv' 2>/dev/null)
}

clear_volumes() {  # $1 = cache | other
  local kind="$1" name size kb n=0 freed=0
  while IFS=$'\t' read -r name size; do
    [[ -n "$name" ]] || continue
    n=1; kb="$(docker_kb "$size")"
    # The bare report shows the non-cache volumes but keeps them out of the reclaimable total:
    # that total is what --all frees, and --all never takes them.
    if [[ "$kind" == other && "$DO_VOLUMES" -eq 0 ]]; then
      info "kept  volume $name  ($(human "$kb"))  — not a build cache; \`aiworks gc --volumes\` removes it"; continue
    fi
    if [[ "$DRY" -eq 1 ]]; then
      info "would remove  volume $name  ($(human "$kb"))"; FREED_KB=$((FREED_KB + kb)); continue
    fi
    if docker volume rm "$name" >/dev/null 2>&1; then
      ok "removed  volume $name  ($(human "$kb"))"; FREED_KB=$((FREED_KB + kb)); freed=1
    else warn "skip  volume $name  — docker refused (in use?)"; fi
  done < <(unattached_volumes "$kind")
  [[ "$n" -eq 0 && "$kind" == cache ]] && info "no unattached build-cache volumes"
  [[ "$n" -eq 0 && "$kind" == other && "$DO_VOLUMES" -eq 1 ]] && info "no other unattached volumes"
  [[ "$freed" -eq 1 && "$(uname -s)" == "Darwin" ]] && info "${c_dim}restart Docker Desktop to hand the freed space back to macOS (its VM disk shrinks on restart)${c_off}"
  return 0
}

clear_docker() {
  step "Docker — build cache · unused images · unattached volumes"
  command -v docker >/dev/null 2>&1 || { info "docker not installed"; return 0; }
  docker info >/dev/null 2>&1 || { warn "skip  docker — the daemon is not running (start Docker Desktop, re-run)"; return 0; }
  local out
  if [[ "$DO_DOCKER" -eq 1 ]]; then
    if [[ "$DRY" -eq 1 ]]; then
      docker system df 2>/dev/null | sed 's/^/    /'
      info "would run: docker builder prune -f  ·  docker image prune -a -f"
    else
      if out="$(docker builder prune -f 2>&1)"; then ok "build cache: $(tail -1 <<<"$out")"
      else warn "skip  docker builder prune — $(tail -1 <<<"$out")"; fi
      # -a: every image no container references, tagged or not. A stopped container still
      # counts as a reference, so nothing a `docker start` needs is taken.
      if out="$(docker image prune -a -f 2>&1)"; then ok "unused images: $(tail -1 <<<"$out")"
      else warn "skip  docker image prune — $(tail -1 <<<"$out")"; fi
    fi
    clear_volumes cache
  fi
  [[ "$DO_VOLUMES" -eq 1 || "$REPORT_ONLY" -eq 1 ]] && clear_volumes other
  return 0
}

# ── sccache (opt-in, one-time host setup) ─────────────────────────────────────────
# The parallel-safe half of the disk story: a cache SERVER, not a locked shared directory,
# so N worktrees can compile at once and still reuse each other's objects.
enable_sccache() {
  step "sccache — parallel-safe rebuild cache"
  if ! command -v sccache >/dev/null 2>&1; then
    if [[ "$DRY" -eq 1 ]]; then info "would: brew install sccache"; else
      command -v brew >/dev/null 2>&1 || die "sccache is missing and Homebrew is not installed — install sccache yourself, then re-run"
      brew install sccache || die "brew install sccache failed"
    fi
  else
    ok "sccache already installed ($(sccache --version 2>/dev/null | head -1))"
  fi
  local cfg="${CARGO_HOME:-$HOME/.cargo}/config.toml"
  if grep -q 'rustc-wrapper' "$cfg" 2>/dev/null; then
    ok "rustc-wrapper already set in $cfg"
  elif [[ "$DRY" -eq 1 ]]; then
    info "would add [build] rustc-wrapper = \"sccache\" to $cfg"
  else
    mkdir -p "$(dirname "$cfg")"
    printf '\n[build]\nrustc-wrapper = "sccache"\n' >> "$cfg"
    ok "wired sccache as rustc-wrapper in $cfg"
  fi
  info "NOTE: sccache does not shrink target/ — it makes the rebuild after a reap cheap."
  info "      CARGO_TARGET_DIR is deliberately NOT set: it would serialize concurrent builds."
}

# ── scheduling ────────────────────────────────────────────────────────────────────
# slack-dispatch sweeps its own worktrees, but only its own, and only while it is running.
# The UI-Delete leftovers are the bigger leak and have nothing to do with that service, so
# they get a host-level job instead of being bolted onto the dispatcher.
#
# The scheduled run is everything in --all except --dispatch (the dispatcher sweeps its own),
# so the weekly job alone keeps the disk in check. --volumes is never scheduled. It defaults to a MORE conservative idle
# threshold than the interactive default: unattended, wiping a target/ someone returns to
# on Monday costs a long rebuild, so a week of silence is the bar rather than three days.
SCHED_LABEL="dev.aiworks.gc"
SCHED_PLIST="$HOME/Library/LaunchAgents/$SCHED_LABEL.plist"
SCHED_LOG="$HOME/Library/Logs/aiworks-gc.log"
SCHED_IDLE_DEFAULT=7

sched_idle() { [[ "$IDLE_SET" -eq 1 ]] && echo "$IDLE_DAYS" || echo "$SCHED_IDLE_DEFAULT"; }

write_plist() {  # $1 = destination path, $2 = idle days
  local self; self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$SCHED_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$self</string>
    <string>--orphans</string>
    <string>--artifacts</string>
    <string>--claude</string>
    <string>--caches</string>
    <string>--docker</string>
    <string>--idle-days</string><string>$2</string>
  </array>
  <!-- Weekly, Sunday 03:00. If the machine is asleep then, launchd runs it on wake. -->
  <key>StartCalendarInterval</key>
  <dict>
    <key>Weekday</key><integer>0</integer>
    <key>Hour</key><integer>3</integer>
    <key>Minute</key><integer>0</integer>
  </dict>
  <!-- A launchd job inherits a minimal PATH; the GC needs git, jq and the paradev CLI. -->
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>$HOME/.paradev/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>StandardOutPath</key><string>$SCHED_LOG</string>
  <key>StandardErrorPath</key><string>$SCHED_LOG</string>
  <key>ProcessType</key><string>Background</string>
  <key>LowPriorityIO</key><true/>
</dict>
</plist>
PLIST
}

cron_line() {
  local self; self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
  printf '0 3 * * 0 %s --orphans --artifacts --claude --caches --docker --idle-days %s >> %s 2>&1\n' "$self" "$1" "$SCHED_LOG"
}

install_schedule() {
  step "Weekly worktree GC"
  local idle; idle="$(sched_idle)"
  if [[ "$(uname -s)" != "Darwin" ]]; then
    info "launchd is macOS-only. Add this to your crontab (\`crontab -e\`):"
    printf '\n      %s\n' "$(cron_line "$idle")"
    return 0
  fi
  if [[ "$DRY" -eq 1 ]]; then
    info "would write  $SCHED_PLIST"
    info "would run    launchctl bootstrap gui/$UID $SCHED_PLIST"
    info "schedule     Sundays 03:00 — --orphans --artifacts --claude --caches --docker --idle-days $idle"
    return 0
  fi
  write_plist "$SCHED_PLIST" "$idle"
  plutil -lint "$SCHED_PLIST" >/dev/null 2>&1 || die "generated plist is malformed: $SCHED_PLIST"
  # bootout first so a re-install replaces cleanly rather than erroring as already-loaded.
  launchctl bootout "gui/$UID/$SCHED_LABEL" >/dev/null 2>&1
  if ! launchctl bootstrap "gui/$UID" "$SCHED_PLIST" 2>/dev/null; then
    launchctl load -w "$SCHED_PLIST" >/dev/null 2>&1 \
      || die "could not load $SCHED_PLIST — load it yourself with: launchctl bootstrap gui/$UID $SCHED_PLIST"
  fi
  ok "installed  $SCHED_PLIST"
  info "runs Sundays 03:00 — --orphans --artifacts --claude --caches --docker --idle-days $idle"
  info "log: $SCHED_LOG   ·   remove with: aiworks gc --uninstall-schedule"
  info "${c_dim}dispatch worktrees are swept by slack-dispatch itself, not by this job${c_off}"
}

uninstall_schedule() {
  step "Weekly worktree GC — remove"
  if [[ ! -f "$SCHED_PLIST" ]]; then info "not installed"; return 0; fi
  if [[ "$DRY" -eq 1 ]]; then info "would remove $SCHED_PLIST"; return 0; fi
  launchctl bootout "gui/$UID/$SCHED_LABEL" >/dev/null 2>&1 \
    || launchctl unload -w "$SCHED_PLIST" >/dev/null 2>&1
  rm -f "$SCHED_PLIST"
  ok "removed  $SCHED_PLIST"
}

schedule_status() {
  step "Weekly worktree GC — status"
  if [[ ! -f "$SCHED_PLIST" ]]; then
    info "not installed  (aiworks gc --install-schedule)"
  else
    ok "plist present  $SCHED_PLIST"
    if launchctl print "gui/$UID/$SCHED_LABEL" >/dev/null 2>&1; then
      ok "loaded in launchd"
    else
      warn "plist exists but is NOT loaded — re-run --install-schedule"
    fi
    info "args: $(sed -n 's/.*<string>\(--[a-z-]*\)<\/string>.*/\1/p' "$SCHED_PLIST" | tr '\n' ' ')"
  fi
  if [[ -f "$SCHED_LOG" ]]; then
    info "log: $SCHED_LOG  (last run $(date -r "$SCHED_LOG" '+%Y-%m-%d %H:%M'))"
    info "${c_dim}tail -20 $SCHED_LOG${c_off}"
  else
    info "log: none yet — the job has not run"
  fi
}

summary() {
  step "Summary"
  if [[ "$DRY" -eq 1 ]]; then
    info "reclaimable: $(human "$FREED_KB")"
    [[ "$REPORT_ONLY" -eq 1 ]] && info "report only — \`aiworks gc --all\` reclaims everything listed above (or pass one selector)"
  else
    ok "reclaimed: $(human "$FREED_KB")"
  fi
  return 0
}

# ── main ──────────────────────────────────────────────────────────────────────────
case "$SCHEDULE" in
  install)   install_schedule; exit 0 ;;
  uninstall) uninstall_schedule; exit 0 ;;
  status)    schedule_status; exit 0 ;;
esac

command -v jq >/dev/null 2>&1 || die "jq is required (brew install jq)"

if [[ "$SCCACHE" -eq 1 ]]; then
  enable_sccache
  [[ "$DO_ORPHANS$DO_ARTIFACTS$DO_DISPATCH$DO_CACHES$DO_DOCKER$DO_CLAUDE$DO_VOLUMES" == "0000000" ]] && exit 0
fi

[[ "$DO_CACHES" -eq 1 ]] && clear_host_caches
[[ "$DO_DOCKER$DO_VOLUMES" != "00" ]] && clear_docker
if [[ "$DO_CACHES$DO_DOCKER$DO_VOLUMES" != "000" && "$DO_ORPHANS$DO_ARTIFACTS$DO_DISPATCH$DO_CLAUDE" == "0000" ]]; then summary; exit 0; fi

command -v paradev >/dev/null 2>&1 || die "the 'paradev' CLI is not on PATH — this GC reads the live workspace list from it and refuses to guess"
[[ -d "$WT_ROOT" ]] || { ok "no $WT_ROOT — nothing to collect"; exit 0; }

LIVE_LIST="$(live_paths)" || die "\`paradev ws list --local --json\` returned nothing usable — refusing to run, since an empty live set would classify every worktree as an orphan"

for proj in "$WT_ROOT"/*; do
  [[ -d "$proj" ]] || continue
  [[ -n "$PROJECT" && "$(basename "$proj")" != "$PROJECT" ]] && continue
  discover "$proj" 1
done

step "Paradev worktrees under $WT_ROOT"
info "live: ${#ALIVE[@]}   ·   orphaned: ${#ORPHANS[@]}   ·   idle threshold: ${IDLE_DAYS}d   ·   dispatch TTL: ${TTL_DAYS}d"
[[ "$DRY" -eq 1 ]] && info "${c_dim}dry run — nothing will be changed${c_off}"

# ── 1. orphans ────────────────────────────────────────────────────────────────────
if [[ "$DO_ORPHANS" -eq 1 ]]; then
  step "Orphans — worktrees Paradev no longer lists"
  [[ "${#ORPHANS[@]}" -eq 0 ]] && info "none"
  for wt in "${ORPHANS[@]:-}"; do
    [[ -n "$wt" ]] || continue
    # I3: liveness first and unconditionally. --force cannot reach past this.
    if reason="$(busy_reason "$wt" 0)"; then warn "skip  $(basename "$wt")  — in use ($reason)"; continue; fi
    if reason="$(git_unsafe_reason "$wt")"; then
      if [[ "$FORCE" -eq 1 ]]; then warn "forcing removal despite: $reason"
      else warn "skip  ${wt#$WT_ROOT/}  — $reason  (--force to override)"; continue; fi
    fi
    remove_worktree "$wt"
  done
fi

# ── 2. build artifacts in IDLE worktrees (live ones included) ─────────────────────
if [[ "$DO_ARTIFACTS" -eq 1 ]]; then
  step "Build artifacts in idle worktrees (target/ · node_modules)"
  busy=0 acted=0
  for wt in "${ALIVE[@]:-}"; do
    [[ -n "$wt" ]] || continue
    # Skipping a BUSY worktree is the invariant working, not a failure — say so out loud
    # rather than printing an empty section that reads like a broken run.
    if reason="$(busy_reason "$wt" "$IDLE_DAYS")"; then
      busy=$((busy + 1)); info "keep  $(basename "$wt")  — in use ($reason)"; continue
    fi
    found=0
    while IFS= read -r art; do
      [[ -n "$art" ]] || continue
      found=1; acted=1; kb="$(size_kb "$art")"; kb="${kb:-0}"
      if [[ "$DRY" -eq 1 ]]; then info "would clear  ${art#$WT_ROOT/}  ($(human "$kb"))"
      else rm -rf "$art" && ok "cleared  ${art#$WT_ROOT/}  ($(human "$kb"))"; fi
      FREED_KB=$((FREED_KB + kb))
    done < <(find "$wt" -maxdepth 3 \( -name target -o -name node_modules \) -type d -prune 2>/dev/null)
    [[ "$found" -eq 0 ]] && dim "none  $(basename "$wt")"
  done
  # --path roots: checkouts outside Paradev. I2 is judged per PROJECT (the dir holding the
  # artifact), so one live repo does not shield its idle neighbours and nothing under a running
  # build is touched. target/ only counts beside a Cargo.toml — elsewhere it is just a name.
  # The workspace itself is an implicit root: its primary clones hold the largest target/ on
  # the machine and are no Paradev worktree, so without this `--all` walks straight past them.
  [[ -n "$WS_ROOT" && -d "$WS_ROOT" && " ${EXTRA_PATHS[*]:-} " != *" $WS_ROOT "* ]] && EXTRA_PATHS+=("$WS_ROOT")
  for root in "${EXTRA_PATHS[@]:-}"; do
    [[ -n "$root" ]] || continue
    [[ -d "$root" ]] || { warn "--path $root is not a directory"; continue; }
    seen=0
    while IFS= read -r art; do
      [[ -n "$art" ]] || continue
      seen=$((seen + 1))
      proj="$(dirname "$art")"
      [[ "$(basename "$art")" == target && ! -f "$proj/Cargo.toml" ]] && continue
      if reason="$(busy_reason "$proj" "$IDLE_DAYS")"; then
        busy=$((busy + 1)); info "keep  ${art#$root/}  — in use ($reason)"; continue
      fi
      acted=1; kb="$(size_kb "$art")"; kb="${kb:-0}"
      if [[ "$DRY" -eq 1 ]]; then info "would clear  $art  ($(human "$kb"))"
      else rm -rf "$art" && ok "cleared  $art  ($(human "$kb"))"; fi
      FREED_KB=$((FREED_KB + kb))
    # Depth 8, not the worktree's 3: a root such as ~/projects holds org/workspace/repo/target
    # (4 deep), and a nested worktree under it goes deeper still. A depth that is too shallow
    # finds nothing and looks like a clean machine — so say so when a root yields nothing.
    done < <(find "$root" -maxdepth 8 \( -name target -o -name node_modules \) -type d -prune 2>/dev/null)
    [[ "$seen" -eq 0 ]] && info "nothing to clear under $root  (searched 8 levels deep)"
  done
  [[ "$acted" -eq 0 && "$busy" -eq 0 ]] && info "nothing to clear"
  [[ "$busy" -gt 0 ]] && info "${c_dim}$busy worktree(s) left alone so their builds keep running — raise --idle-days to be stricter${c_off}"
fi

# ── 3. dispatch worktrees past their TTL ──────────────────────────────────────────
if [[ "$DO_DISPATCH" -eq 1 ]]; then
  step "slack-dispatch worktrees older than ${TTL_DAYS}d"
  hits=0
  for wt in "${ALIVE[@]:-}" "${ORPHANS[@]:-}"; do
    [[ -n "$wt" ]] || continue
    case "$wt" in */slack/req-*) ;; *) continue ;; esac
    # Age by the worktree root's own mtime; liveness is still checked separately below.
    if [[ -n "$(find "$wt" -maxdepth 0 -newermt "-${TTL_DAYS} days" 2>/dev/null)" ]]; then
      dim "skip  $(basename "$wt")  — younger than ${TTL_DAYS}d"; continue
    fi
    hits=$((hits + 1))
    if reason="$(busy_reason "$wt" 0)"; then warn "skip  $(basename "$wt")  — in use ($reason)"; continue; fi
    if reason="$(git_unsafe_reason "$wt")"; then
      if [[ "$FORCE" -eq 1 ]]; then warn "forcing removal despite: $reason"
      else warn "skip  $(basename "$wt")  — $reason  (--force to override)"; continue; fi
    fi
    # Keep Paradev's own list in sync when the worktree is still a live workspace.
    wsid="$(live_id_for "$wt")"
    if [[ -n "$wsid" ]]; then
      if [[ "$DRY" -eq 1 ]]; then info "would also: paradev ws archive --local $wsid"
      else paradev ws archive --local "$wsid" >/dev/null 2>&1 || warn "paradev ws archive --local $wsid failed — removing the directory anyway"; fi
    fi
    remove_worktree "$wt"
  done
  [[ "$hits" -eq 0 ]] && info "none past TTL"
fi

# ── 4. Claude Code worktrees past their TTL ───────────────────────────────────────
# `claude --worktree` and the Agent tool's worktree isolation leave <workspace>/.claude/worktrees/<name>
# behind, and nothing lists which are still wanted — so the only evidence is the same I2 and git
# checks every other reap passes: untouched for the TTL, no process inside, nothing uncommitted
# or unpushed. The branch outlives the directory (`branch -d`), so committed work is never lost;
# a DETACHED head has no branch to outlive it, so one holding commits on no ref is kept.
if [[ "$DO_CLAUDE" -eq 1 && -n "$WS_ROOT" && -d "$WS_ROOT/.claude/worktrees" ]]; then
  step "Claude Code worktrees idle ${TTL_DAYS}d+ under $WS_ROOT/.claude/worktrees"
  hits=0 kept=0
  for wt in "$WS_ROOT"/.claude/worktrees/*; do
    [[ -d "$wt" ]] || continue
    if reason="$(busy_reason "$wt" "$TTL_DAYS")"; then kept=$((kept + 1)); dim "keep  $(basename "$wt")  — in use ($reason)"; continue; fi
    hits=$((hits + 1))
    reason="$(git_unsafe_reason "$wt")" || {
      reason=
      if ! git -C "$wt" symbolic-ref -q HEAD >/dev/null 2>&1 \
         && [[ -z "$(git -C "$wt" for-each-ref --contains HEAD 2>/dev/null)" ]]; then
        reason="detached HEAD holds commits on no branch"
      fi
    }
    if [[ -n "$reason" ]]; then
      if [[ "$FORCE" -eq 1 ]]; then warn "forcing removal despite: $reason"
      else warn "skip  $(basename "$wt")  — $reason  (--force to override)"; continue; fi
    fi
    # A lock left by a finished agent would make `git worktree remove` refuse and leave the
    # registration behind; the liveness checks above already proved nothing is using it.
    [[ "$DRY" -eq 1 ]] || git -C "$wt" worktree unlock "$wt" >/dev/null 2>&1
    remove_worktree "$wt"
  done
  [[ "$hits" -eq 0 ]] && info "none past TTL  ($kept in use)"
fi

summary
