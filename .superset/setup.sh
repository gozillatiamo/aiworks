#!/usr/bin/env bash
#
# Workspace setup — mani multi-repo workspace.
#
#   .superset/setup.sh [-v|--verbose] [--harnesses claude,cursor,codex]
#                       [--reconfigure-harnesses]
#
# Output is QUIET by default (only warnings, errors, and the closing summary). Pass
# -v/--verbose for the full step-by-step log when debugging. The first main-workspace run opens a
# Harness multi-select when `harnesses` is absent/empty; worktrees never prompt.
#
# 0. Selects the shared supported Agent Harnesses in the main workspace. The optional local
#    active subset later controls CLI install/auth, plugins, and native status lines. A linked
#    worktree reuses the main workspace and machine login state.
# 1. Symlinks your PERSONAL, git-ignored local config from the root workspace FIRST — before
#    host tooling / aiworks sync / anything else, so it's already linked if a later step aborts
#    AND so aiworks + every step after read it: workspace.config.local.yaml (runtime override
#    of workspace.config.yaml) and .claude/settings.local.json (your local Claude Code
#    settings). Neither is tracked, so a fresh worktree carries neither. SUPERSET_LOCAL
#    (default symlink) → =skip to manage them yourself. Best-effort — a missing source is
#    simply skipped.
# 2. Symlinks the ADAPTER credentials NEXT — the tracker / notify / VCS adapters each read a
#    git-ignored scripts/<adapter>/.env (Jira / Slack / GitLab creds). A fresh worktree carries
#    none, so the adapters would run against stub .env; provision them from the root workspace
#    BEFORE host tooling / aiworks sync so every step after (and any adapter call during sync)
#    has real credentials. Honors SUPERSET_ENV like the rest of .env provisioning (default
#    symlink; =copy snapshots per-worktree; =skip leaves them). Best-effort — a missing source
#    is simply skipped.
# 3. Ensures the host CLI tooling is present — installs (if missing) jq, used by aiworks
#    itself (.code-workspace generation, VS Code settings merge) and the tracker/notify
#    adapters (Homebrew / apt, else the official static binary); ngrok, used by the run
#    phase's optional third-party hook (run.sh Phase 4 can tunnel a port through it; macOS: Homebrew, Linux:
#    the official apt repo, else a static binary); glab, the GitLab CLI the VCS adapter
#    (scripts/vcs/) drives (Homebrew, else the official release tarball); pnpm, the package
#    manager the pnpm-based repos need for the step-6 dependency install (corepack, else
#    Homebrew / npm -g / the official standalone installer); and dap, the Debug Adapter Protocol
#    client the debugging-code skill drives (Homebrew tap AlmogBaku/tap/dap, else the official
#    install script). Best-effort.
# 4. `aiworks sync -y` clones + FULLY onboards every product repo declared under
#    products[] in workspace.config.yaml (via the generated mani.d/<product>.yaml)
#    — repos are gitignored and don't travel with a new git worktree. Full onboard
#    toolchain (codegraph index, skill packs, adapter symlinks, selected Harness projections,
#    Cursor/VS Code
#    search re-inclusion, scripts/dev.sh, lifecycle hooks); -y skips its prompt.
# 5. Copies the REAL local state from the root workspace into this worktree — a fresh
#    worktree carries none of its own: every .env / .env.* (every repo + .superset/.env;
#    the adapter .env are done in step 2) recursively, AND every repo's seeded db-data
#    Postgres cluster. Runs before the MCP services so they come up on real config + a seeded DB.
# 6. Installs Node dependencies in every repo that has a package.json
#    (pnpm when the repo uses pnpm, npm otherwise — aiworks does not do this), then
#    seeds any missing repo .env from .env.example.
# 6b. Maps the seeded player-site subdomains to 127.0.0.1 in /etc/hosts — paotl.<domain>
#    (PAOTUNG) and ohnbl.<domain> (OHANABET), where <domain> is OFB_DOMAIN_NAME from
#    agent-webservice/.env (default oneforbet.local) — so a themed player site resolves
#    locally by host (host-based theme resolution; see README "Visit a site by its site
#    code"). Runs after the .env step so it reads the real domain. Idempotent (adds ONLY
#    the names not already mapped) + best-effort (needs root; warns and continues).
# 7. Starts the shared MCP service containers, then reports which repos still
#    need their .env reviewed.
#
# Idempotent — safe to re-run.
#
set -euo pipefail

# Always operate from the workspace root, where mani.yaml lives.
cd "$(dirname "$0")/.."
source .superset/lib.sh

# Quiet by default; -v/--verbose flips on the full step log. Exported so lib.sh's log() (reads
# $VERBOSE at call-time) and the child `aiworks sync` both honour it.
export VERBOSE="${VERBOSE:-0}"
HARNESS_SELECTION=""
RECONFIGURE_HARNESSES=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -v|--verbose) export VERBOSE=1; shift ;;
    --reconfigure-harnesses) RECONFIGURE_HARNESSES=1; shift ;;
    --harnesses) HARNESS_SELECTION="${2:-}"; [[ -n "$HARNESS_SELECTION" ]] || { err "--harnesses needs a value"; exit 2; }; shift 2 ;;
    --harnesses=*) HARNESS_SELECTION="${1#--harnesses=}"; shift ;;
    -h|--help)    sed -n '3,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)            err "unknown option: $1"; exit 2 ;;
  esac
done

if ! command -v mani >/dev/null 2>&1; then
  err "'mani' is not installed — run 'brew install mani', then re-run setup."
  exit 1
fi

# ── Setup progress lock (per-worktree; git-ignored under .superset/run/). Written the moment
# real work begins and removed on exit via trap. A fresh Superset worktree starts a Claude Code
# session BEFORE this long clone+onboard finishes, so the SessionStart health check
# (.claude/hooks/repo-health-check.sh) reads this lock to steer Claude to WAIT rather than treat
# an un-cloned repo as missing — and, crucially, to tell "setup is still running" apart from
# "setup never ran / crashed": a graceful failure trips the EXIT trap and removes the lock (the
# user already saw the error), while a hard kill (kill -9 / crash / power loss) skips the trap and
# leaves a STALE lock the health check detects by testing the recorded pid's liveness. Best-effort:
# a failed write never breaks setup. Placed AFTER the --help/mani-missing exits so neither leaves
# a lock behind.
SETUP_LOCK=".superset/run/setup.lock"
mkdir -p .superset/run 2>/dev/null || true
trap 'rm -f "$SETUP_LOCK" 2>/dev/null || true' EXIT INT TERM
{
  printf 'pid=%s\n'            "$$"
  printf 'started_epoch=%s\n'  "$(date +%s)"
  printf 'started=%s\n'        "$(date +%Y-%m-%dT%H:%M:%S)"
} > "$SETUP_LOCK" 2>/dev/null || true

# ── Resolve the root workspace — the source of the git-ignored local state a fresh worktree
# carries NONE of. Superset sets SUPERSET_ROOT_PATH; for a MANUAL `git worktree` (no Superset)
# it's unset, so fall back to git's MAIN worktree — the root checkout holding the real
# git-ignored state (always the first entry of `git worktree list`). When this IS the main
# worktree it equals $PWD, so has_root stays 0 and the provisioning steps below correctly no-op.
# Resolved up here (not inside step 5) because step 1 below needs it before anything else runs.
root_ws="${SUPERSET_ROOT_PATH:-}"
if [[ -z "$root_ws" ]]; then
  root_ws="$(git worktree list --porcelain 2>/dev/null | awk '/^worktree /{sub(/^worktree /,""); print; exit}')"
  [[ -n "$root_ws" && "$(cd "$root_ws" 2>/dev/null && pwd)" != "$PWD" ]] \
    && log "Not under Superset — provisioning git-ignored state from git's main worktree: $root_ws"
fi
has_root=0
if [[ -n "$root_ws" && -d "$root_ws" && "$(cd "$root_ws" && pwd)" != "$PWD" ]]; then
  has_root=1
else
  log "No separate root workspace — skipping the root state copy (this is the root/main worktree, or a standalone checkout). Set SUPERSET_ROOT_PATH=<path> to copy from a specific checkout."
fi

# ── 0. Shared supported Agent Harness selection ───────────────────────────────
# Only the main workspace owns the first-run picker. Linked worktrees inherit shared support and
# must never open installers/login prompts during automated setup.
if [[ "$has_root" == 0 ]]; then
  if [[ -n "$HARNESS_SELECTION" && "$RECONFIGURE_HARNESSES" == 1 ]]; then
    scripts/aiworks harnesses configure --harnesses "$HARNESS_SELECTION" --reconfigure
  elif [[ -n "$HARNESS_SELECTION" ]]; then
    scripts/aiworks harnesses configure --harnesses "$HARNESS_SELECTION"
  elif [[ "$RECONFIGURE_HARNESSES" == 1 ]]; then
    scripts/aiworks harnesses configure --reconfigure
  else
    scripts/aiworks harnesses configure
  fi
else
  log "Agent harnesses: reusing the root workspace's shared supported set."
fi

# ── 1. Personal, git-ignored LOCAL config FIRST — before host tooling / aiworks sync / anything
# else, so it's already linked if a later step aborts AND so aiworks and every step after read
# it: workspace.config.local.yaml (runtime override of workspace.config.yaml — see
# docs/agents/language.md) and .claude/settings.local.json (your local Claude Code settings).
# Neither is tracked, so a fresh worktree carries neither — link each at the root's so your prefs
# follow you in. SUPERSET_LOCAL (default symlink) → =skip to manage them yourself. A missing
# source file is simply skipped (best-effort, never aborts).
if [[ "$has_root" == 1 ]]; then
  local_mode="${SUPERSET_LOCAL:-symlink}"
  if [[ "$local_mode" == skip ]]; then
    log "personal local config: SUPERSET_LOCAL=skip — leaving workspace.config.local.yaml / .claude/settings.local.json as-is."
  else
    for rel in workspace.config.local.yaml .claude/settings.local.json; do
      if [[ ! -f "$root_ws/$rel" ]]; then log "no $rel at the root workspace — skipping (nothing to link)."; continue; fi
      if [[ -L "$rel" && "$(readlink "$rel")" == "$root_ws/$rel" ]]; then log "$rel already symlinked to the root workspace."; continue; fi
      mkdir -p "$(dirname "$rel")"
      rm -f "$rel" 2>/dev/null   # replace any stale link / copied file with the link
      if ln -s "$root_ws/$rel" "$rel" 2>/dev/null; then log "$rel → root workspace (symlinked; personal, shared across your worktrees)."
      else warn "could not symlink $rel from the root workspace."; fi
    done
  fi
fi

# ── 2. Adapter credentials NEXT — the tracker / notify / VCS adapters (scripts/tracker,
# scripts/notify, scripts/vcs) each read a git-ignored .env holding real creds (Jira, Slack,
# GitLab). A fresh worktree carries none, so the adapters would run against stub .env. Provision
# each from the root workspace up front — BEFORE host tooling / aiworks sync — so every step
# after (and any adapter call during sync) has real credentials. Honors SUPERSET_ENV like the
# general .env sweep in step 5 (default symlink; =copy snapshots per-worktree; =skip leaves them);
# step 5 prunes the top-level scripts/ so each adapter .env is provisioned here in exactly one place.
if [[ "$has_root" == 1 ]]; then
  adapter_env_mode="${SUPERSET_ENV:-symlink}"
  if [[ "$adapter_env_mode" == skip ]]; then
    log "adapter .env: SUPERSET_ENV=skip — leaving scripts/*/.env as-is."
  else
    if [[ "$adapter_env_mode" == symlink ]]; then log "Symlinking adapter .env (scripts/*/.env) from the root workspace ($root_ws)…"
    else                                          log "Copying adapter .env (scripts/*/.env) from the root workspace ($root_ws)…"; fi
    adapter_env_count=0
    while IFS= read -r -d '' rel; do
      rel="${rel#./}"
      mkdir -p "$(dirname "$rel")"
      if [[ "$adapter_env_mode" == symlink ]]; then
        if [[ -L "$rel" && "$(readlink "$rel")" == "$root_ws/$rel" ]]; then adapter_env_count=$((adapter_env_count + 1)); continue; fi
        rm -f "$rel" 2>/dev/null   # replace any stale link / copied file with the link
        if ln -s "$root_ws/$rel" "$rel" 2>/dev/null; then echo "    linked $rel"; adapter_env_count=$((adapter_env_count + 1))
        else warn "could not symlink $rel"; fi
      else
        [[ -L "$rel" ]] && rm -f "$rel"   # was a symlink → drop it before copying the file in
        if cp "$root_ws/$rel" "$rel" 2>/dev/null; then echo "    copied $rel"; adapter_env_count=$((adapter_env_count + 1))
        else warn "could not copy $rel"; fi
      fi
    done < <(cd "$root_ws" && find scripts -type f \( -name '.env' -o -name '.env.*' \) ! -name '.env.example' -print0)
    adapter_env_verb="linked"; [[ "$adapter_env_mode" == copy ]] && adapter_env_verb="copied"
    log "$adapter_env_verb $adapter_env_count adapter .env file(s) from the root workspace."
  fi
fi

# ── 3. Host CLI prerequisites (mac/linux). jq for aiworks itself (.code-workspace generation,
# VS Code settings merge) + the tracker/notify adapters — so it comes first; ngrok so the run
# phase's optional third-party hook can tunnel a local port; glab (GitLab CLI) for the VCS adapter;
# pnpm so step 5 can install deps for the pnpm-based repos (else node_install skips them); uv for
# Python-backed workspace tools and triage MCPs; dap (Debug Adapter Protocol client) for the
# debugging-code skill. Best-effort — guarded so a failure never aborts setup.
log "Ensuring host tooling (jq, ngrok, glab, pnpm, uv, dap, headroom)…"
ensure_jq || true
ensure_ngrok || true
ensure_glab || true
ensure_pnpm || true
ensure_uv || true
ensure_dap || true
# Selected Harness CLIs are a hard prerequisite, unlike optional convenience tooling. The main
# workspace may install/login interactively; worktrees reuse that machine state.
if [[ "$has_root" == 0 ]]; then
  ensure_agent_harnesses || { err "one or more selected Agent harnesses are not usable"; exit 1; }
fi
# The headroom compression engine, BEFORE the plugin below: the plugin's hooks and MCP launcher
# shell out to this binary, and a plugin installed without it fails open (no compression, no
# badge, no error). Gated by headroom.enabled in workspace.config.yaml.
ensure_headroom || true
# Claude plugins declared in .claude/settings.json, installed at PROJECT scope — the root and
# every clone that declares one, so a repo-only session is served by its own project too.
# Declaring is not installing — measured: a repo whose settings.json
# carried enabledPlugins still answered NOT-FOUND for caveman:caveman until the install ran.
# After ensure_jq, since it reads the settings with jq.
ensure_harness_plugins || true
ensure_harness_statuslines || true

# ── 4. Clone + FULLY onboard every repo declared in workspace.config.yaml products[]. Runs the
# full `aiworks add` toolchain per repo (codegraph index, skill packs, adapter symlinks into
# each repo + .git/info/exclude, Cursor .cursorindexingignore / VS Code search re-inclusion,
# scripts/dev.sh, the .superset lifecycle hooks). Idempotent — already-onboarded repos SKIP.
# -y skips the Proceed prompt so setup stays non-interactive.
log "aiworks sync -y (clone + fully onboard every product repo)…"
sync_args=(-y); [[ "$VERBOSE" == 1 ]] && sync_args+=(--verbose)
scripts/aiworks sync "${sync_args[@]}"

# ── 5. Bring the REAL local state (git-ignored, so a fresh worktree carries NONE of it) into
# this worktree from the root workspace — by DEFAULT as symlinks (one source of truth; cheap):
#   • every .env / .env.* file (except .env.example, which is committed upstream and already
#     travels with the clone), recursively, preserving each file's relative path — every
#     repo's env AND .superset/.env (read by the MCP service containers in step 7). The adapter
#     .env under scripts/ are provisioned in step 2, so the top-level scripts/ is pruned below.
#     SUPERSET_ENV (default symlink) → symlink each at the root's (edit once, every worktree
#     sees it), =copy for an independent per-worktree snapshot, or =skip to manage them yourself.
#   • <repo>/db-data — a seeded local Postgres cluster a DB repo's containers bind-mount;
#     without it the local DB comes up empty. Every <repo>/db-data dir found in the root
#     workspace is provisioned. SUPERSET_DB_DATA (default symlink — instant, no big copy,
#     no sudo) → symlink the root's, =copy for an isolated per-worktree copy, or =skip to
#     manage it yourself.
# (Your personal workspace.config.local.yaml + .claude/settings.local.json are provisioned
# FIRST in step 1 above, and the adapter scripts/*/.env in step 2 — before host tooling /
# sync — not here.)
# Runs BEFORE the MCP services start so they come up on real config + a seeded DB, not defaults.
# root_ws / has_root were resolved at the top; the root stays the source of truth (an existing
# file/link at the destination is replaced to match it).
if [[ "$has_root" == 1 ]]; then
  # Env provisioning mode → SUPERSET_ENV (default: symlink). symlink keeps ONE source of truth
  # (the root's file); copy snapshots it per-worktree; skip leaves the worktree's env alone.
  env_mode="${SUPERSET_ENV:-symlink}"
  if [[ "$env_mode" == skip ]]; then
    log "env files: SUPERSET_ENV=skip — leaving them as-is."
  else
    if [[ "$env_mode" == symlink ]]; then log "Symlinking .env / .env.* from the root workspace ($root_ws)…"
    else                                  log "Copying .env / .env.* from the root workspace ($root_ws)…"; fi
    env_count=0
    while IFS= read -r -d '' rel; do
      rel="${rel#./}"
      mkdir -p "$(dirname "$rel")"
      if [[ "$env_mode" == symlink ]]; then
        if [[ -L "$rel" && "$(readlink "$rel")" == "$root_ws/$rel" ]]; then env_count=$((env_count + 1)); continue; fi
        rm -f "$rel" 2>/dev/null   # replace any stale link / copied file with the link
        if ln -s "$root_ws/$rel" "$rel" 2>/dev/null; then echo "    linked $rel"; env_count=$((env_count + 1))
        else warn "could not symlink $rel"; fi
      else
        [[ -L "$rel" ]] && rm -f "$rel"   # was a symlink → drop it before copying the file in
        if cp "$root_ws/$rel" "$rel" 2>/dev/null; then echo "    copied $rel"; env_count=$((env_count + 1))
        else warn "could not copy $rel"; fi
      fi
    done < <(cd "$root_ws" && find . \
        \( -path ./scripts -o -name node_modules -o -name .git -o -name .next -o -name dist -o -name build -o -name target -o -name .venv -o -name db-data \) -prune \
        -o -type f \( -name '.env' -o -name '.env.*' \) ! -name '.env.example' -print0)
    env_verb="linked"; [[ "$env_mode" == copy ]] && env_verb="copied"
    log "$env_verb $env_count env file(s) from the root workspace."
  fi

  # <repo>/db-data — seeded local Postgres clusters (git-ignored). A DB repo's containers
  # bind-mount its db-data subdirs, so without it the local DB comes up empty. Every
  # <repo>/db-data dir found in the root workspace is provisioned here. Provisioning mode →
  # SUPERSET_DB_DATA (default: symlink). See the env note above (same step) for the trade-offs.
  db_mode="${SUPERSET_DB_DATA:-symlink}"
  if [[ "$db_mode" == skip ]]; then
    log "db-data: SUPERSET_DB_DATA=skip — leaving seeded DB clusters as-is."
  else
    for db_src in "$root_ws"/*/db-data; do
      [[ -d "$db_src" ]] || continue
      db_repo="$(basename "$(dirname "$db_src")")"
      db_dst="$db_repo/db-data"
      if [[ ! -d "$db_repo" ]]; then
        warn "$db_repo not cloned here — skipping its db-data provisioning."
      elif [[ "$db_mode" == symlink ]]; then
        # Point this worktree's db-data at the root's seeded cluster. Docker (Linux native)
        # resolves the symlink when it sets up the bind mounts, so the containers read the
        # root's PGDATA — no big copy and no sudo to read the 0700 dirs. All worktrees + root
        # then share ONE physical DB.
        if [[ -L "$db_dst" && "$(readlink "$db_dst")" == "$db_src" ]]; then
          log "$db_dst already symlinked to the root workspace ($db_src)."
        else
          # A real dir in the way must go first — likely root-owned (PGDATA = container uid),
          # so its removal may need sudo. Best-effort; never abort setup.
          if [[ -e "$db_dst" && ! -L "$db_dst" ]]; then
            if ! rm -rf "$db_dst" 2>/dev/null; then
              if command -v sudo >/dev/null 2>&1; then
                warn "$db_dst: removing the existing per-worktree copy needs root (PGDATA owned by the container uid) — sudo may prompt…"
                sudo rm -rf "$db_dst" || warn "$db_dst: could not remove the existing copy — remove it by hand, then re-run."
              else
                warn "$db_dst: a real copy is in the way and can't be removed (no sudo). Remove it by hand, or set SUPERSET_DB_DATA=copy."
              fi
            fi
          fi
          rm -f "$db_dst" 2>/dev/null   # drop any stale / wrong-target symlink
          if [[ ! -e "$db_dst" ]] && ln -s "$db_src" "$db_dst"; then
            log "$db_dst → $db_src (symlinked; shared with the root workspace)."
          else
            warn "$db_dst: could not symlink to the root workspace (a real dir may remain). Remove it and re-run, or use SUPERSET_DB_DATA=copy."
          fi
        fi
      else
        # copy mode — an ISOLATED per-worktree DB. Mirror with rsync (diffs only — cheap on
        # re-run); cp -a as a fallback. Trailing "/" (rsync) and "/." (cp) copy the CONTENTS
        # in so re-runs don't nest the dir.
        [[ -L "$db_dst" ]] && rm -f "$db_dst"   # was a symlink → drop it before copying in
        log "Copying $db_dst (seeded local DB) from the root workspace…"
        mkdir -p "$db_dst"
        # On LINUX, native Docker bind-mounts preserve the postgres CONTAINER uid/gid on the
        # host: PGDATA is owned by uid ~999 mode 0700, so the host user can't read it (macOS
        # Docker Desktop's VM file-sharing remaps to the host user, so this never bites there).
        # A plain rsync/cp then fails with "Permission denied" (rsync exit 23) and the DB is
        # left unseeded. Retry under sudo — `-a`/`-p` preserve uid/gid so THIS worktree's
        # postgres container (same uid) can use the data. Best-effort: never abort setup.
        db_cp() { if command -v rsync >/dev/null 2>&1; then rsync -a "$db_src/" "$db_dst/"; else cp -a "$db_src/." "$db_dst/"; fi; }
        if db_cp 2>/dev/null; then
          log "$db_dst is in place."
        elif command -v sudo >/dev/null 2>&1; then
          warn "$db_dst: host user can't read the source — Postgres' PGDATA is owned by the container uid (Linux Docker). Retrying with sudo (may prompt for your password)…"
          if command -v rsync >/dev/null 2>&1; then sudo rsync -a "$db_src/" "$db_dst/"; else sudo cp -a "$db_src/." "$db_dst/"; fi \
            && log "$db_dst is in place (copied with sudo)." \
            || warn "$db_dst copy still failed. Copy it by hand (ideally with the $db_repo containers stopped):  sudo rsync -a \"$db_src/\" \"$PWD/$db_dst/\""
        else
          warn "$db_dst: permission denied and 'sudo' not available. Copy it by hand (root needed — PGDATA is owned by the container uid):  rsync -a \"$db_src/\" \"$PWD/$db_dst/\"  (run as root, or stop the $db_repo containers first)."
        fi
      fi
    done
  fi

fi

# ── 6. Install Node dependencies in every repo that has a package.json (aiworks does not).
log "Installing Node dependencies…"
for repo in */; do
  repo="${repo%/}"
  [[ -e "$repo/.git" && -f "$repo/package.json" ]] || continue
  node_install "$repo"
done

# .env check: after the root copy above, fall back to .env.example for any repo still without
# a .env, and tell the human which backend/frontend repos still need their environment filled.
log "Checking .env files…"
ENV_TODO=()
for repo in */; do
  repo="${repo%/}"
  [[ -e "$repo/.git" ]] || continue
  if [[ -f "$repo/.env.example" && ! -f "$repo/.env" ]]; then
    cp "$repo/.env.example" "$repo/.env"
    warn "$repo/.env created from .env.example — fill in real values."
    ENV_TODO+=("$repo/.env")
  fi
  # repos whose compose stack reads .env.local (e.g. the backend) need it locally
  if grep -qs '\.env\.local' "$repo"/docker-compose*.yml 2>/dev/null && [[ ! -f "$repo/.env.local" ]]; then
    warn "$repo/.env.local is MISSING but required by its docker-compose — create it before running."
    ENV_TODO+=("$repo/.env.local")
  fi
done

# NOTE: Cursor (.cursorindexingignore) and VS Code (.vscode/settings.json) search
# re-inclusion, plus the per-repo adapter symlinks, are handled by `aiworks sync` above
# (the `aiworks add` toolchain, per repo) — no longer duplicated here.

# ── 6b. Local player-site host aliases. A player site picks its theme + config from the request
# HOST (host-based theme resolution). We standardize the local domain on OFB_DOMAIN_NAME (from
# agent-webservice/.env, default oneforbet.local) and map the two seeded site subdomains to
# 127.0.0.1, so http://paotl.<domain>:3004 (PAOTUNG) and http://ohnbl.<domain>:3002 (OHANABET)
# resolve locally. See the README "Visit a site by its site code" section. Runs AFTER the .env
# step above so it reads the real domain. Idempotent (only the missing names are added) and
# best-effort (needs root; warns and continues) — never aborts setup.
ofb_domain="oneforbet.local"
if [[ -f agent-webservice/.env ]]; then
  d="$(sed -n 's/^[[:space:]]*OFB_DOMAIN_NAME=[[:space:]]*"\{0,1\}\([^"#[:space:]]*\).*/\1/p' agent-webservice/.env | tail -n1)"
  [[ -n "$d" ]] && ofb_domain="$d"
fi
log "Ensuring local player-site host aliases (paotl.$ofb_domain, ohnbl.$ofb_domain → 127.0.0.1)…"
ensure_hosts_entries 127.0.0.1 "paotl.$ofb_domain" "ohnbl.$ofb_domain" || true

# ── 7. Start the shared, long-lived MCP service containers (one container shared by every
# client/agent over SSE — replaces the old per-client `docker run` servers that orphaned
# on crash). Reads .superset/.env (copied from the root in step 5) for DATABASE_URI etc.
# Idempotent and self-skipping if docker is unavailable. See .superset/mcp-compose.yml.
log "Starting shared MCP services…"
if [[ "$VERBOSE" == 1 ]]; then ./.superset/mcp-services.sh up || true
else ./.superset/mcp-services.sh up >/dev/null 2>&1 || true; fi

# ── conclusion (always shown, even when quiet — the run's closing section) ──────────
conclude "Workspace ready. Projects:"
mani list projects

if [[ "${#ENV_TODO[@]}" -gt 0 ]]; then
  warn "ACTION REQUIRED — set the environment values in:"
  printf '      %s\n' "${ENV_TODO[@]}"
fi
conclude "Next: .superset/run.sh [product]"
